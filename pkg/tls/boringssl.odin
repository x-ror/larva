#+build linux, windows
#+private
package lava_tls

import "core:c"

// The BoringSSL symbols this package uses, and no other package sees: what a transport
// needs is Client.

// libssl before libcrypto: a static link resolves left to right. `foreign import`
// takes only literals, hence the relative paths (as pkg/html does for lexbor).
when ODIN_OS == .Windows {
	// Windows is not built in CI (Linux-first); scripts/build-windows.ps1 does not yet
	// build BoringSSL, so a Windows link fails loudly on the missing archive rather than
	// picking up some other OpenSSL.
	foreign import boringssl {"../../.deps/boringssl/lib/ssl.lib", "../../.deps/boringssl/lib/crypto.lib"}
} else {
	// libssl is C++: libstdc++ comes along, which costs nothing at run time — JSC
	// already loads it into every Larva process.
	foreign import boringssl {
		"../../.deps/boringssl/lib/libssl.a",
		"../../.deps/boringssl/lib/libcrypto.a",
		"system:stdc++",
	}
}

SSL_CTX :: distinct rawptr
SSL :: distinct rawptr
SSL_METHOD :: distinct rawptr
SSL_SESSION :: distinct rawptr
X509_VERIFY_PARAM :: distinct rawptr
X509 :: distinct rawptr
X509_STORE :: distinct rawptr
CRYPTO_BUFFER :: distinct rawptr

// SSL_get_error result codes (openssl/ssl.h) that the transports act on. BoringSSL
// reports a TCP close without close_notify as SSL_ERROR_SYSCALL with a zero return,
// never as an SSL_ERROR_SSL reason (OpenSSL 3's SSL_R_UNEXPECTED_EOF_WHILE_READING).
SSL_ERROR_SSL :: 1
SSL_ERROR_WANT_READ :: 2
SSL_ERROR_WANT_WRITE :: 3
SSL_ERROR_SYSCALL :: 5
SSL_ERROR_ZERO_RETURN :: 6

SSL_VERIFY_PEER :: 0x01
SSL_SESS_CACHE_CLIENT :: 0x0001
TLSEXT_NAMETYPE_host_name :: 0
TLS1_2_VERSION :: 0x0303
// RFC 8879 CertificateCompressionAlgorithm.
TLSEXT_cert_compression_brotli :: 2

// ssl_cert_decompression_func_t (openssl/ssl.h).
Cert_Decompress_Proc :: #type proc "c" (
	ssl: SSL,
	out: ^CRYPTO_BUFFER,
	uncompressed_len: c.size_t,
	input: [^]u8,
	in_len: c.size_t,
) -> c.int

// SSL_CTX_sess_set_new_cb's callback: 1 takes ownership of `session`.
New_Session_Proc :: #type proc "c" (ssl: SSL, session: SSL_SESSION) -> c.int

// Every binding below returns int/void/pointer: BoringSSL has no `_Bool` return among
// them (§4 FFI ABI), so none is declared `-> bool`.
@(default_calling_convention = "c")
foreign boringssl {
	TLS_method :: proc() -> SSL_METHOD ---
	SSL_CTX_new :: proc(method: SSL_METHOD) -> SSL_CTX ---
	SSL_CTX_free :: proc(ctx: SSL_CTX) ---
	SSL_CTX_set_default_verify_paths :: proc(ctx: SSL_CTX) -> c.int ---
	SSL_CTX_set_verify :: proc(ctx: SSL_CTX, mode: c.int, callback: rawptr) ---
	SSL_CTX_set_min_proto_version :: proc(ctx: SSL_CTX, version: u16) -> c.int ---

	// ClientHello knobs (#6).
	SSL_CTX_set_strict_cipher_list :: proc(ctx: SSL_CTX, str: cstring) -> c.int ---
	SSL_CTX_set1_group_ids :: proc(ctx: SSL_CTX, group_ids: [^]u16, num_group_ids: c.size_t) -> c.int ---
	SSL_CTX_set_verify_algorithm_prefs :: proc(ctx: SSL_CTX, prefs: [^]u16, num_prefs: c.size_t) -> c.int ---
	// Returns 0 on success — the inverse of every other setter here.
	SSL_CTX_set_alpn_protos :: proc(ctx: SSL_CTX, protos: [^]u8, protos_len: c.size_t) -> c.int ---
	SSL_CTX_set_grease_enabled :: proc(ctx: SSL_CTX, enabled: c.int) ---
	SSL_CTX_set_permute_extensions :: proc(ctx: SSL_CTX, enabled: c.int) ---
	SSL_CTX_enable_ocsp_stapling :: proc(ctx: SSL_CTX) ---
	SSL_CTX_enable_signed_cert_timestamps :: proc(ctx: SSL_CTX) ---
	SSL_CTX_set1_requested_trust_anchors :: proc(ctx: SSL_CTX, ids: [^]u8, ids_len: c.size_t) -> c.int ---
	SSL_CTX_add_cert_compression_alg :: proc(ctx: SSL_CTX, alg_id: u16, compress: rawptr, decompress: Cert_Decompress_Proc) -> c.int ---
	SSL_CTX_set_session_cache_mode :: proc(ctx: SSL_CTX, mode: c.int) -> c.int ---
	SSL_CTX_sess_set_new_cb :: proc(ctx: SSL_CTX, cb: New_Session_Proc) ---
	SSL_set_enable_ech_grease :: proc(ssl: SSL, enable: c.int) ---
	// Returns 0 on success, as SSL_CTX_set_alpn_protos does.
	SSL_add_application_settings :: proc(ssl: SSL, proto: [^]u8, proto_len: c.size_t, settings: [^]u8, settings_len: c.size_t) -> c.int ---
	SSL_set_alps_use_new_codepoint :: proc(ssl: SSL, use_new: c.int) ---
	SSL_get0_alpn_selected :: proc(ssl: SSL, out_data: ^[^]u8, out_len: ^c.uint) ---
	SSL_set_server_padding_request :: proc(ssl: SSL, num_bytes: u16) ---
	CRYPTO_BUFFER_alloc :: proc(out_data: ^[^]u8, len: c.size_t) -> CRYPTO_BUFFER ---
	CRYPTO_BUFFER_free :: proc(buf: CRYPTO_BUFFER) ---

	SSL_new :: proc(ctx: SSL_CTX) -> SSL ---
	SSL_free :: proc(ssl: SSL) ---
	SSL_set_fd :: proc(ssl: SSL, fd: c.int) -> c.int ---
	SSL_set1_host :: proc(ssl: SSL, hostname: cstring) -> c.int ---
	SSL_get0_param :: proc(ssl: SSL) -> X509_VERIFY_PARAM ---
	X509_VERIFY_PARAM_set1_ip_asc :: proc(param: X509_VERIFY_PARAM, ipasc: cstring) -> c.int ---
	SSL_set_tlsext_host_name :: proc(ssl: SSL, name: cstring) -> c.int ---
	SSL_get_servername :: proc(ssl: SSL, type: c.int) -> cstring ---
	SSL_set_session :: proc(ssl: SSL, session: SSL_SESSION) -> c.int ---
	SSL_SESSION_free :: proc(session: SSL_SESSION) ---
	SSL_get_ex_new_index :: proc(argl: c.long, argp, unused, dup_unused, free_func: rawptr) -> c.int ---
	SSL_set_ex_data :: proc(ssl: SSL, idx: c.int, data: rawptr) -> c.int ---
	SSL_get_ex_data :: proc(ssl: SSL, idx: c.int) -> rawptr ---
	SSL_connect :: proc(ssl: SSL) -> c.int ---
	SSL_read :: proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int ---
	SSL_write :: proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int ---
	SSL_get_error :: proc(ssl: SSL, ret: c.int) -> c.int ---

	// X509 store access, used by the platform root-loading hook
	// (load_platform_roots) to inject CA certificates the default verify paths
	// don't cover — notably the native Windows certificate store.
	SSL_CTX_get_cert_store :: proc(ctx: SSL_CTX) -> X509_STORE ---
	X509_STORE_add_cert :: proc(store: X509_STORE, x: X509) -> c.int ---
	d2i_X509 :: proc(px: ^X509, in_: ^[^]byte, len: c.long) -> X509 ---
	X509_free :: proc(x: X509) ---

	// The thread's error queue: cleared before an SSL call so a stale entry cannot be
	// read as this call's.
	ERR_clear_error :: proc() ---
	ERR_peek_error :: proc() -> u32 ---
}
