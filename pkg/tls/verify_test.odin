#+build linux
#+test
package lava_tls

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import profile "lava:pkg/profile"

// What a client refuses: a certificate no trusted root signed, and one for another host.
// Nothing else in the tree fails when either check is gone, since every test origin is one
// the client should trust.
//
// The server is BoringSSL's, at the other end of a socketpair and driven from the test's
// own thread a step at a time, so no name is resolved and nothing is timed. testdata is a
// test CA, a leaf it signed, and a self-signed certificate of the same key, names and
// usages as the leaf. Both are verify.larva.test, 192.0.2.1 and 2001:db8::1,
// valid for a century. The key is a fixture, used for nothing else; the CA's was not kept.

@(private = "file")
TEST_CA :: #directory + "/testdata/ca.pem"
@(private = "file")
TRUSTED_CERT :: #directory + "/testdata/server.pem"
@(private = "file")
UNTRUSTED_CERT :: #directory + "/testdata/untrusted.pem"
@(private = "file")
TEST_KEY :: #directory + "/testdata/server.key"

@(private = "file")
SSL_FILETYPE_PEM :: 1

// X509_V_* (openssl/x509.h): why a chain was refused.
@(private = "file")
X509_V_OK :: 0
@(private = "file")
X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY :: 20
@(private = "file")
X509_V_ERR_HOSTNAME_MISMATCH :: 62
@(private = "file")
X509_V_ERR_IP_ADDRESS_MISMATCH :: 64

// The server half of BoringSSL, which production code never needs.
foreign import boringssl_server {
	"../../.deps/boringssl/lib/libssl.a",
	"../../.deps/boringssl/lib/libcrypto.a",
	"system:stdc++",
}

@(default_calling_convention = "c", private = "file")
foreign boringssl_server {
	SSL_CTX_use_certificate_chain_file :: proc(ctx: SSL_CTX, file: cstring) -> c.int ---
	SSL_CTX_use_PrivateKey_file :: proc(ctx: SSL_CTX, file: cstring, type: c.int) -> c.int ---
	SSL_accept :: proc(ssl: SSL) -> c.int ---
	SSL_session_reused :: proc(ssl: SSL) -> c.int ---
	SSL_get_SSL_CTX :: proc(ssl: SSL) -> SSL_CTX ---
	SSL_CTX_load_verify_locations :: proc(ctx: SSL_CTX, ca_file: cstring, ca_dir: cstring) -> c.int ---
	SSL_get_verify_result :: proc(ssl: SSL) -> c.long ---
}

@(private = "file")
g_trust_once: sync.Once

// trust_test_ca adds the test CA to the shared client context's roots, once. Not through
// SSL_CERT_FILE: that is the process's, read when the context is first built, so a test
// would have to set it before the runner starts its threads.
@(private = "file")
trust_test_ca :: proc(client: ^Client) {
	sync.once_do(&g_trust_once, proc(data: rawptr) {
		SSL_CTX_load_verify_locations(SSL_get_SSL_CTX((cast(^Client)data).ssl), TEST_CA, nil)
	}, client)
}

@(private = "file")
server_ctx :: proc(t: ^testing.T, cert: cstring) -> SSL_CTX {
	ctx := SSL_CTX_new(TLS_method())
	testing.expect(t, SSL_CTX_use_certificate_chain_file(ctx, cert) == 1, "server certificate")
	testing.expect(t, SSL_CTX_use_PrivateKey_file(ctx, TEST_KEY, SSL_FILETYPE_PEM) == 1, "server key")
	return ctx
}

// Attempt is one connection to a server: how the client's handshake ended, BoringSSL's
// reason, and whether it resumed a session.
@(private = "file")
Attempt :: struct {
	io:      IO,
	verify:  c.long,
	resumed: bool,
}

@(private = "file")
connect :: proc(t: ^testing.T, ctx: SSL_CTX, host: string, cache: ^Session_Cache = nil) -> (a: Attempt) {
	a.io = .Would_Block_Read
	fds: [2]posix.FD

	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) == .OK, "socketpair") {
		return
	}

	defer posix.close(fds[0])
	defer posix.close(fds[1])
	posix.fcntl(fds[0], .SETFL, posix.O_NONBLOCK)
	posix.fcntl(fds[1], .SETFL, posix.O_NONBLOCK)
	server := SSL_new(ctx)
	defer SSL_free(server)
	SSL_set_fd(server, c.int(fds[1]))
	client: Client
	made := client_init(&client, uintptr(fds[0]), host, &profile.default_profile().tls, cache)

	if !testing.expectf(t, made, "%s: client_init", host) {
		return
	}

	defer client_destroy(&client)
	trust_test_ca(&client)

	// Far more steps than a handshake's flights; it ends when the client's half does.
	for _ in 0 ..< 32 {
		if a.io = client_handshake(&client); a.io != .Would_Block_Read {
			break
		}

		ERR_clear_error()
		SSL_accept(server)
		ERR_clear_error()
	}

	a.verify = SSL_get_verify_result(client.ssl)

	if a.io == .Ok {
		a.resumed = SSL_session_reused(client.ssl) == 1
		// BoringSSL's server sends its tickets with its first write; the client's read takes
		// them in, and they reach `cache`.
		SSL_accept(server)
		buf := [1]byte{'x'}
		testing.expectf(t, SSL_write(server, &buf, 1) == 1, "%s: the server's write", host)
		n, io := client_read(&client, buf[:])
		testing.expectf(t, n == 1 && io == .Ok, "%s: the client's read: %d %v", host, n, io)
	}

	return
}

@(test)
handshake_refuses_a_certificate_it_cannot_verify :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Case :: struct {
		cert:   cstring,
		host:   string,
		io:     IO,
		verify: c.long,
	}
	// The first three are what the refusals are measured against: the same certificate,
	// the same server, the same client.
	cases := []Case {
		{TRUSTED_CERT, "verify.larva.test", .Ok, X509_V_OK},
		{TRUSTED_CERT, "192.0.2.1", .Ok, X509_V_OK},
		{TRUSTED_CERT, "2001:db8::1", .Ok, X509_V_OK},
		{UNTRUSTED_CERT, "verify.larva.test", .Failed, X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY},
		{UNTRUSTED_CERT, "192.0.2.1", .Failed, X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY},
		{TRUSTED_CERT, "other.larva.test", .Failed, X509_V_ERR_HOSTNAME_MISMATCH},
		{TRUSTED_CERT, "192.0.2.2", .Failed, X509_V_ERR_IP_ADDRESS_MISMATCH},
		{TRUSTED_CERT, "2001:db8::2", .Failed, X509_V_ERR_IP_ADDRESS_MISMATCH},
	}

	for tc in cases {
		ctx := server_ctx(t, tc.cert)
		defer SSL_CTX_free(ctx)
		got := connect(t, ctx, tc.host)
		trust := "a trusted" if tc.cert == TRUSTED_CERT else "an untrusted"
		testing.expectf(
			t,
			got.io == tc.io && got.verify == tc.verify,
			"%s certificate at %s: want %v (verify %d), got %v (verify %d)",
			trust,
			tc.host,
			tc.io,
			tc.verify,
			got.io,
			got.verify,
		)
	}
}

// "192.0.2.9." is an address to core:net and not to BoringSSL: a host that cannot be
// checked gets no connection, rather than one that checks nothing.
@(test)
a_host_that_cannot_be_checked_gets_no_connection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	client: Client
	defer client_destroy(&client)
	made := client_init(&client, 0, "192.0.2.9.", &profile.default_profile().tls, nil)
	testing.expect(t, !made, "192.0.2.9.: client_init made a connection")
}

// A resumed handshake carries no certificate, so nothing verifies it: a session may be
// offered only to the host it was verified for, and a server that ignores it is verified
// like any other.
@(test)
a_session_does_not_vouch_for_another_host :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ctx := server_ctx(t, TRUSTED_CERT)
	defer SSL_CTX_free(ctx)
	cache: Session_Cache
	defer session_cache_destroy(&cache)

	first := connect(t, ctx, "verify.larva.test", &cache)
	testing.expectf(t, first.io == .Ok && !first.resumed, "first connection: %v", first)
	again := connect(t, ctx, "verify.larva.test", &cache)
	testing.expectf(t, again.io == .Ok && again.resumed, "same host again: want a resumed one, got %v", again)
	untrusted := server_ctx(t, UNTRUSTED_CERT)
	defer SSL_CTX_free(untrusted)
	full := connect(t, untrusted, "verify.larva.test", &cache)
	testing.expectf(
		t,
		full.io == .Failed && full.verify == X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY,
		"same host, a server that ignores the session: want refused (verify 20), got %v",
		full,
	)
	other := connect(t, ctx, "other.larva.test", &cache)
	testing.expectf(t, other.io == .Failed, "another host, over the first one's session: want refused, got %v", other)

	// An IP literal keeps and offers none. The wrong address comes before and after the
	// right one: a session of either kind is there to be offered.
	for host in ([]string{"192.0.2.2", "192.0.2.1", "192.0.2.2"}) {
		ip := connect(t, ctx, host, &cache)
		want: IO = .Ok if host == "192.0.2.1" else .Failed
		testing.expectf(t, ip.io == want && !ip.resumed, "%s: want %v, not resumed, got %v", host, want, ip)
	}
}
