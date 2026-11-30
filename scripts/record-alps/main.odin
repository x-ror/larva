#+build linux
// record-alps: the TLS half of `node scripts/record-h2-preface.mjs --alps` (#7). A
// one-connection BoringSSL server on 127.0.0.1 that selects h2 by ALPN and negotiates
// ALPS (application_settings) for it, which no Node TLS stack can: OpenSSL has no ALPS.
// Chrome's ALPS value — the HTTP/2 SETTINGS it sends inside the handshake when a server
// takes ALPS — is printed as hex and the program exits. The recorder writes it to
// tests/h2/, and pkg/profile's alps_settings is read off it.
//
//   odin run scripts/record-alps -- <cert.pem> <key.pem>
//
// Prints `port <n>` once listening, then `alps <hex>` (or `alps none` when the client
// did not negotiate ALPS) after the handshake.
package record_alps

import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"

// The server half of BoringSSL: pkg/tls keeps its own bindings to itself.
foreign import boringssl {
	"../../.deps/boringssl/lib/libssl.a",
	"../../.deps/boringssl/lib/libcrypto.a",
	"system:stdc++",
}

SSL_FILETYPE_PEM :: 1
SSL_TLSEXT_ERR_OK :: 0
SSL_TLSEXT_ERR_ALERT_FATAL :: 2

SSL_CTX :: distinct rawptr
SSL :: distinct rawptr

Alpn_Select_Proc :: #type proc "c" (
	ssl: SSL,
	out: ^[^]u8,
	out_len: ^u8,
	input: [^]u8,
	in_len: c.uint,
	arg: rawptr,
) -> c.int

@(default_calling_convention = "c")
foreign boringssl {
	TLS_method :: proc() -> rawptr ---
	SSL_CTX_new :: proc(method: rawptr) -> SSL_CTX ---
	SSL_new :: proc(ctx: SSL_CTX) -> SSL ---
	SSL_free :: proc(ssl: SSL) ---
	SSL_set_fd :: proc(ssl: SSL, fd: c.int) -> c.int ---
	SSL_add_application_settings :: proc(ssl: SSL, proto: [^]u8, proto_len: c.size_t, settings: [^]u8, settings_len: c.size_t) -> c.int ---
	SSL_CTX_use_certificate_chain_file :: proc(ctx: SSL_CTX, file: cstring) -> c.int ---
	SSL_CTX_use_PrivateKey_file :: proc(ctx: SSL_CTX, file: cstring, type: c.int) -> c.int ---
	SSL_CTX_set_alpn_select_cb :: proc(ctx: SSL_CTX, cb: Alpn_Select_Proc, arg: rawptr) ---
	SSL_accept :: proc(ssl: SSL) -> c.int ---
	SSL_has_application_settings :: proc(ssl: SSL) -> c.int ---
	SSL_get0_peer_application_settings :: proc(ssl: SSL, out_data: ^[^]u8, out_len: ^c.size_t) ---
}

// select_h2 picks h2 and enables ALPS for it on this connection, with an empty
// settings value of the server's own (the value Chrome sends does not depend on it).
select_h2 :: proc "c" (
	ssl: SSL,
	out: ^[^]u8,
	out_len: ^u8,
	input: [^]u8,
	in_len: c.uint,
	arg: rawptr,
) -> c.int {
	list := input[:in_len]
	for i := 0; i < len(list); {
		n := int(list[i])

		if string(list[i + 1:i + 1 + n]) == "h2" {
			out^ = raw_data(list[i + 1:])
			out_len^ = u8(n)
			SSL_add_application_settings(ssl, raw_data(list[i + 1:]), 2, nil, 0)
			return SSL_TLSEXT_ERR_OK
		}

		i += 1 + n
	}

	return SSL_TLSEXT_ERR_ALERT_FATAL
}

main :: proc() {
	if len(os.args) != 3 {
		fmt.eprintln("usage: record-alps <cert.pem> <key.pem>")
		os.exit(2)
	}

	ctx := SSL_CTX_new(TLS_method())
	cert := strings.clone_to_cstring(os.args[1])
	key := strings.clone_to_cstring(os.args[2])

	if ctx == nil ||
	   SSL_CTX_use_certificate_chain_file(ctx, cert) != 1 ||
	   SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1 {
		fmt.eprintln("record-alps: cannot load the certificate or key")
		os.exit(1)
	}

	SSL_CTX_set_alpn_select_cb(ctx, select_h2, nil)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if err != nil {
		fmt.eprintln("record-alps: listen:", err)
		os.exit(1)
	}

	endpoint, _ := net.bound_endpoint(listener)
	fmt.printfln("port %d", endpoint.port)

	// Chrome may open a connection it never completes (a preconnect); the first one
	// whose handshake finishes is the recording.
	for {
		client, _, accept_err := net.accept_tcp(listener)

		if accept_err != nil {
			os.exit(1)
		}

		ssl := SSL_new(ctx)
		SSL_set_fd(ssl, c.int(client))

		if SSL_accept(ssl) != 1 {
			SSL_free(ssl)
			net.close(client)
			continue
		}

		if SSL_has_application_settings(ssl) != 1 {
			fmt.println("alps none")
		} else {
			data: [^]u8
			n: c.size_t
			SSL_get0_peer_application_settings(ssl, &data, &n)
			// An empty value is printed as `-`, so the line always has a field.
			sb := strings.builder_make()
			for b in data[:n] {
				fmt.sbprintf(&sb, "%02x", b)
			}

			fmt.printfln("alps %s", strings.to_string(sb) if n > 0 else "-")
		}

		os.exit(0)
	}
}
