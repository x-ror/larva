#+build linux, windows
package lava_tls

import "base:runtime"
import "core:c"
import "core:net"
import "core:strings"
import "core:sync"
import profile "lava:pkg/profile"

// The TLS client under pkg/http's HTTPS transport, which carries every request a
// page makes: its navigation, its scripts, and its fetch() and XMLHttpRequest.
// The bindings (boringssl.odin) are only the client-side symbols the non-blocking
// handshake/read/write needs, plus the ClientHello knobs a client profile sets (#6, #8).
//
// Why BoringSSL (#6): sites behind Cloudflare/Akamai fingerprint the ClientHello
// (JA3/JA4), and OpenSSL cannot produce Chrome's — no GREASE, no extension permutation,
// no brotli certificate compression, no ALPS, no trust-anchor IDs. BoringSSL is what
// Chrome itself links. It is built from a pinned commit as static archives by
// scripts/build-boringssl.sh into .deps/boringssl (§2 step 5: see NOTICE and
// agents/prompts/odin-feature-reference/sdk-watch.json). Static, never next to a system
// libssl: both define every SSL_* symbol.
//
// Non-blocking model: a Client runs on the same non-blocking fd the plaintext path uses.
// Each operation answers an IO; on Would_Block_* the caller re-arms the loop watcher for
// that direction and calls again when the fd is ready.

// IO is what one operation on a connection came to. The cleartext path of a transport
// answers in it too.
IO :: enum {
	Ok,
	Would_Block_Read,
	Would_Block_Write,
	Closed, // an orderly end: TCP EOF in the clear, or a TLS close_notify
	Unclean_EOF, // TLS without close_notify: no proof the peer meant to stop there
	Failed,
}

// Client is one TLS connection over a socket the caller owns. The zero value is none.
Client :: struct {
	ssl: SSL,
}

// g_tls_ctx is a process-wide client context, created lazily on the first https://
// fetch. SSL_CTX is reference-counted and safe to share across the SSL_new of every
// request. It is never freed — it lives for the process, like g_fetch_cancel_class.
@(private = "file")
g_tls_ctx: SSL_CTX
// g_tls_ctx_once makes the lazy build race-safe when several threads' (page dispatcher
// workers') first https fetches collide. A failed build leaves g_tls_ctx nil and is not
// retried (every step is deterministic, not transient).
@(private = "file")
g_tls_ctx_once: sync.Once

// Where a connection's SSL keeps its ^Session_Cache, for on_new_session. Allocated
// once, with the context, and read-only after that.
@(private = "file")
g_cache_index: c.int = -1

// Session_Cache holds the TLS sessions (TLS 1.3 tickets, PSKs) one Larva session was
// issued (docs/LARVA.md decision 3): the newest resumable one per SNI host name, so a
// second connection to a host offers it as Chrome does (profile.session_resumption).
// BoringSSL keeps no client-side cache of its own; it hands each new session to
// on_new_session. The zero value is an empty cache, and one that never met a TLS
// host allocates nothing.
//
// Each live SSL made with the cache points at it: it must not move, and must outlive
// them. A session is shared by the server thread and the page workers, hence the mutex.
// The map and its keys are the heap's explicitly: the callback runs under
// runtime.default_context().
// Deviation: Chrome partitions its session cache by network isolation key (top-level
// site); within one Larva session, two sites' pages share resumption to a host.
Session_Cache :: struct {
	mutex:    sync.Mutex,
	sessions: map[string]SSL_SESSION,
}

// A bound on one cache, so a crawl over many hosts holds at most this many sessions (a
// few KB each). Past it an arbitrary entry is dropped — a lost resumption is a full
// handshake, never a failure.
@(private = "file")
SESSION_CACHE_MAX :: 256

// session_cache_destroy frees what the cache holds and leaves it empty. No SSL made with
// it may be live.
session_cache_destroy :: proc(cache: ^Session_Cache) {
	for host, session in cache.sessions {
		SSL_SESSION_free(session)
		delete(host, runtime.heap_allocator())
	}

	delete(cache.sessions)
	cache^ = {}
}

// client_init starts a connection to `host` over the connected socket `fd`, with SNI and
// certificate verification set to it, and the profile's ClientHello. The handshake is
// client_handshake's.
//
// Params:
//   cache  Where the connection resumes a session from and keeps the ones it is issued;
//          it must outlive the Client. nil for a connection that must do neither.
// Returns:
//   false, with `client` still none, on any setup failure.
client_init :: proc(client: ^Client, fd: uintptr, host: string, p: ^profile.TLS_Profile, cache: ^Session_Cache) -> bool {
	client.ssl = new_client(fd, host, p, cache)

	if client.ssl == nil {
		ERR_clear_error()
		return false
	}

	return true
}

// client_live reports whether client_init made a connection client_destroy has not ended.
client_live :: proc(client: ^Client) -> bool {
	return client.ssl != nil
}

// client_handshake takes the handshake one step; .Ok once it is done.
client_handshake :: proc(client: ^Client) -> IO {
	ERR_clear_error()
	ret := SSL_connect(client.ssl)
	return .Ok if ret == 1 else io_result(client, ret)
}

// client_read reads some of the decrypted stream; n is 0 unless io is .Ok.
client_read :: proc(client: ^Client, buf: []byte) -> (n: int, io: IO) {
	ERR_clear_error()
	ret := SSL_read(client.ssl, raw_data(buf), ssl_length(buf))

	if ret > 0 {
		return int(ret), .Ok
	}

	return 0, io_result(client, ret)
}

// client_write sends some of `data`; n is 0 unless io is .Ok.
client_write :: proc(client: ^Client, data: []byte) -> (n: int, io: IO) {
	ERR_clear_error()
	ret := SSL_write(client.ssl, raw_data(data), ssl_length(data))

	if ret > 0 {
		return int(ret), .Ok
	}

	return 0, io_result(client, ret)
}

// client_alpn returns the protocol the server picked by ALPN, "" when it picked none (the
// connection is then HTTP/1.1). A view into the connection, valid while it lives.
client_alpn :: proc(client: ^Client) -> string {
	data: [^]u8
	n: c.uint
	SSL_get0_alpn_selected(client.ssl, &data, &n)
	return string(data[:n]) if n > 0 else ""
}

// client_destroy ends the connection without a close_notify and leaves `client` none. The
// socket is the caller's. A no-op on none.
client_destroy :: proc(client: ^Client) {
	if client.ssl != nil {
		SSL_free(client.ssl)
		client.ssl = nil
	}
}

// io_result maps a failed SSL call. A close_notify is an orderly end. A peer that closes
// TCP without one is common, but proves nothing: anyone on the path can forge the FIN, so
// a transport may accept it only where its framing shows the message was complete.
// Anything else — a reset, a record that fails to authenticate — is a failure.
@(private = "file")
io_result :: proc(client: ^Client, ret: c.int) -> IO {
	e := SSL_get_error(client.ssl, ret)
	ERR_clear_error()
	switch e {
	case SSL_ERROR_WANT_READ:
		return .Would_Block_Read
	case SSL_ERROR_WANT_WRITE:
		return .Would_Block_Write
	case SSL_ERROR_ZERO_RETURN:
		return .Closed
	case SSL_ERROR_SYSCALL:
		// BoringSSL reports a TCP close without close_notify here, with a zero return.
		return .Unclean_EOF if ret == 0 else .Failed
	}

	return .Failed
}

@(private = "file")
ssl_length :: proc(b: []byte) -> c.int {
	return c.int(min(len(b), int(max(c.int))))
}

// client_ctx returns the shared client SSL_CTX, building it on first use: the
// default profile's ClientHello, system trust store for verification, peer
// verification on (so a bad cert fails the handshake), and a TLS 1.2 floor. Returns
// nil if the context could not be created. set_default_verify_paths honours the
// SSL_CERT_FILE / SSL_CERT_DIR environment variables.
//
// TRUST STORE: set_default_verify_paths reads BoringSSL's compiled-in locations
// (/etc/ssl/cert.pem, /etc/ssl/certs), which hold the distro roots on Debian/Ubuntu
// and Fedora alike, but NOT the native Windows certificate store. So we then call the
// platform root hook (load_platform_roots): a no-op on Linux, and on Windows it
// loads the machine ROOT/CA stores into this context's X509_STORE.
@(private = "file")
client_ctx :: proc() -> SSL_CTX {
	sync.once_do(&g_tls_ctx_once, build_ctx)
	return g_tls_ctx
}

// new_client builds a per-request SSL bound to the connected socket `fd`, with SNI
// and certificate hostname verification set to `host`, and the profile's per-connection
// ClientHello settings. Returns nil on any setup failure. The returned SSL is
// client_init's Client's, freed by client_destroy before `cache`, whose sessions it resumes
// from and adds to; nil for a connection that must do neither. Every connection offers
// the profile's ALPN list and ALPS, so its JA4 is Chrome's; pkg/http speaks HTTP/2 when
// the server picks h2.
@(private)
new_client :: proc(fd: uintptr, host: string, p: ^profile.TLS_Profile, cache: ^Session_Cache = nil) -> SSL {
	// The shared context carries the default profile's ClientHello settings, so another
	// profile over it would send a hello that matches no browser. A second profile needs
	// a context of its own; until there is one, it gets no connection.
	if p != &profile.default_profile().tls {
		return nil
	}

	ctx := client_ctx()

	if ctx == nil {
		return nil
	}

	ssl := SSL_new(ctx)

	if ssl == nil {
		return nil
	}

	// SSL_set_fd takes an int. On Windows req.fd is a SOCKET (a uintptr-wide kernel
	// handle); narrowing to c.int is the documented convention and real socket values
	// fit.
	if SSL_set_fd(ssl, c.int(fd)) != 1 {
		SSL_free(ssl)
		return nil
	}

	// Verification needs a NUL-terminated host. BoringSSL copies it into its own
	// storage, so a temp-allocator cstring scoped to this proc is sufficient.
	chost, clone_err := strings.clone_to_cstring(host, context.temp_allocator)

	if clone_err != nil {
		SSL_free(ssl)
		return nil
	}

	// An IP-literal host verifies against the certificate's iPAddress SAN (not a DNS
	// name) and must NOT be sent as SNI (RFC 6066 forbids IP literals there). A DNS
	// name uses SNI + DNS-name verification. Fail closed: if any of these setup calls
	// fails we must not proceed with weaker (or no) verification.
	if host_is_ip(host) {
		if X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), chost) != 1 {
			SSL_free(ssl)
			return nil
		}
	} else {
		if SSL_set_tlsext_host_name(ssl, chost) != 1 || SSL_set1_host(ssl, chost) != 1 {
			SSL_free(ssl)
			return nil
		}

		if cache != nil {
			if SSL_set_ex_data(ssl, g_cache_index, cache) != 1 {
				SSL_free(ssl)
				return nil
			}

			resume_session(ssl, cache, host)
		}
	}

	if !configure_ssl(ssl, p) {
		SSL_free(ssl)
		return nil
	}

	return ssl
}

// host_is_ip reports whether host is an IPv4 or IPv6 literal (so it should be
// verified as an IP address rather than a DNS name). The transport delivers IPv6
// literals bracket-stripped (e.g. "::1"), matching net.parse_ip6_address.
@(private = "file")
host_is_ip :: proc(host: string) -> bool {
	if _, ok := net.parse_ip4_address(host); ok {
		return true
	}

	if _, ok := net.parse_ip6_address(host); ok {
		return true
	}

	return false
}

// configure_ctx applies a profile's context-wide ClientHello settings. false when
// BoringSSL rejects one, which fails the context closed: a half-applied profile would
// send a ClientHello that matches no browser, which is worse than no HTTPS.
//
// Node:
//   n/a — the oracle is Chrome 158's recorded ClientHello
//   (tests/tls/chrome-158-linux.clienthello.hex); pkg/tls/fingerprint_test.odin
//   compares Larva's against it field by field and by JA4.
@(private = "file")
configure_ctx :: proc(ctx: SSL_CTX, p: ^profile.TLS_Profile) -> bool {
	if SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1 {
		return false
	}

	if p.cipher_list != nil && SSL_CTX_set_strict_cipher_list(ctx, p.cipher_list) != 1 {
		return false
	}

	if len(p.groups) > 0 && SSL_CTX_set1_group_ids(ctx, raw_data(p.groups), c.size_t(len(p.groups))) != 1 {
		return false
	}

	if len(p.sigalgs) > 0 &&
	   SSL_CTX_set_verify_algorithm_prefs(ctx, raw_data(p.sigalgs), c.size_t(len(p.sigalgs))) != 1 {
		return false
	}

	if len(p.alpn) > 0 && SSL_CTX_set_alpn_protos(ctx, raw_data(p.alpn), c.size_t(len(p.alpn))) != 0 {
		return false
	}

	if len(p.trust_anchors) > 0 &&
	   SSL_CTX_set1_requested_trust_anchors(ctx, raw_data(p.trust_anchors), c.size_t(len(p.trust_anchors))) != 1 {
		return false
	}

	// Advertised only where a decoder is linked (brotli_decompress is nil on a
	// target without one): offering an algorithm we then fail to decode would turn a
	// server's compressed Certificate into a handshake failure.
	if p.cert_compression_brotli && brotli_decompress != nil {
		if SSL_CTX_add_cert_compression_alg(ctx, TLSEXT_cert_compression_brotli, nil, brotli_decompress) != 1 {
			return false
		}
	}

	SSL_CTX_set_grease_enabled(ctx, c.int(p.grease))
	SSL_CTX_set_permute_extensions(ctx, c.int(p.permute_extensions))

	if p.ocsp_stapling {
		SSL_CTX_enable_ocsp_stapling(ctx)
	}

	if p.signed_cert_timestamps {
		SSL_CTX_enable_signed_cert_timestamps(ctx)
	}

	if p.session_resumption {
		SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_CLIENT)
		SSL_CTX_sess_set_new_cb(ctx, on_new_session)
	}

	return true
}

// configure_ssl applies the settings BoringSSL takes only per connection: ALPS is
// one (BoringSSL has no SSL_CTX form of it). false when BoringSSL rejects one, which
// fails the connection closed for the reason configure_ctx gives.
@(private = "file")
configure_ssl :: proc(ssl: SSL, p: ^profile.TLS_Profile) -> bool {
	SSL_set_enable_ech_grease(ssl, c.int(p.ech_grease))

	if p.server_padding_request >= 0 {
		SSL_set_server_padding_request(ssl, u16(p.server_padding_request))
	}

	if p.alps_protocol != "" {
		SSL_set_alps_use_new_codepoint(ssl, c.int(p.alps_new_codepoint))
		proto := transmute([]u8)p.alps_protocol

		if SSL_add_application_settings(
			   ssl,
			   raw_data(proto),
			   len(proto),
			   raw_data(p.alps_settings),
			   len(p.alps_settings),
		   ) !=
		   1 {
			return false
		}
	}

	return true
}

@(private = "file")
build_ctx :: proc() {
	method := TLS_method()

	if method == nil {
		return
	}

	ctx := SSL_CTX_new(method)

	if ctx == nil {
		return
	}

	// Fail closed if the trust store can't be loaded (verification would have nothing
	// to check against) or the profile can't be applied.
	if SSL_CTX_set_default_verify_paths(ctx) != 1 || !configure_ctx(ctx, &profile.default_profile().tls) {
		SSL_CTX_free(ctx)
		return
	}

	g_cache_index = SSL_get_ex_new_index(0, nil, nil, nil, nil)

	if g_cache_index < 0 {
		SSL_CTX_free(ctx)
		return
	}

	// Add any platform-native roots (Windows cert store) on top of the defaults.
	// Best-effort: if it loads nothing, a missing root fails the handshake closed — it
	// never weakens verification.
	load_platform_roots(ctx)
	SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nil)
	g_tls_ctx = ctx
}

// resume_session offers the cached session for `host`, if any. SSL_set_session
// takes its own reference, so the cache keeps its one.
@(private = "file")
resume_session :: proc(ssl: SSL, cache: ^Session_Cache, host: string) {
	sync.guard(&cache.mutex)

	if sess, ok := cache.sessions[host]; ok {
		SSL_set_session(ssl, sess)
	}
}

// on_new_session stores a session the server just issued in the connection's cache,
// keyed by the SNI name the connection was made with. A connection without a cache (the
// caller gave none, or the host is an IP literal, which has no SNI) keeps nothing:
// returning 0 leaves BoringSSL its reference. Returning 1 takes ownership of the reference BoringSSL passes in.
@(private = "file")
on_new_session :: proc "c" (ssl: SSL, session: SSL_SESSION) -> c.int {
	context = runtime.default_context()
	cache := cast(^Session_Cache)SSL_get_ex_data(ssl, g_cache_index)
	name := SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name)

	if cache == nil || name == nil {
		return 0
	}

	host := string(name)
	sync.guard(&cache.mutex)

	if old, ok := cache.sessions[host]; ok {
		SSL_SESSION_free(old)
		cache.sessions[host] = session
		return 1
	}

	if len(cache.sessions) >= SESSION_CACHE_MAX {
		for k, v in cache.sessions {
			SSL_SESSION_free(v)
			delete_key(&cache.sessions, k)
			delete(k, runtime.heap_allocator())
			break
		}
	}

	key, err := strings.clone(host, runtime.heap_allocator())

	if err != nil {
		return 0
	}

	if cache.sessions == nil {
		cache.sessions = make(map[string]SSL_SESSION, runtime.heap_allocator())
	}

	cache.sessions[key] = session
	return 1
}
