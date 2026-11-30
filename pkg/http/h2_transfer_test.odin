#+build linux
#+test
package larva_http

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import eventloop "lava:pkg/eventloop"
import proxy "lava:pkg/http/proxy"
import net_session "lava:pkg/session"

// fetch() over HTTP/2 end to end (#7): an in-process TLS server (BoringSSL, the archives
// pkg/tls links, plus nghttp2's server side) on 127.0.0.1 selects h2 by ALPN and answers
// by path, and the tests drive a real transfer through the event loop. The client trusts
// the server through SSL_CERT_FILE, which BoringSSL's default verify paths honour
// (testdata/h2: a test CA and a leaf for 127.0.0.1 and localhost, valid for a century; the key is a
// test fixture, never used for anything else).
//
// What these pin is the transport's own: that redirects, cookies, request bodies, flow
// control both ways, interim responses, resets and GOAWAY come out of an HTTP/2 exchange
// as they do out of an HTTP/1.1 one. The bytes of the preface are the oracle's
// (h2_fingerprint_test.odin).

@(private = "file")
TEST_CA :: #directory + "/testdata/h2/ca.pem"
@(private = "file")
TEST_CERT :: #directory + "/testdata/h2/server.pem"
@(private = "file")
TEST_KEY :: #directory + "/testdata/h2/server.key"
// Over the 6 MiB stream window Larva advertises (and under the 15 MiB connection one):
// the server stalls at the window unless the client sends WINDOW_UPDATE as it reads.
@(private = "file")
BIG_BODY :: 8 * 1024 * 1024
// Over the server's 65535-byte default window: the request body goes out only as the
// server's WINDOW_UPDATEs come back.
@(private = "file")
POST_BODY :: 300 * 1024

@(private = "file")
SSL_FILETYPE_PEM :: 1
@(private = "file")
SSL_TLSEXT_ERR_OK :: 0
@(private = "file")
SSL_TLSEXT_ERR_NOACK :: 3

@(private = "file")
Alpn_Select_Proc :: #type proc "c" (
	ssl: SSL,
	out: ^[^]u8,
	out_len: ^u8,
	input: [^]u8,
	in_len: c.uint,
	arg: rawptr,
) -> c.int

// The server half of BoringSSL, which production code never needs, and what drives it:
// pkg/tls keeps its own bindings to itself.
foreign import boringssl_server {
	"../../.deps/boringssl/lib/libssl.a",
	"../../.deps/boringssl/lib/libcrypto.a",
	"system:stdc++",
}

@(private = "file")
SSL_CTX :: distinct rawptr
@(private = "file")
SSL :: distinct rawptr

@(default_calling_convention = "c", private = "file")
foreign boringssl_server {
	TLS_method :: proc() -> rawptr ---
	SSL_CTX_new :: proc(method: rawptr) -> SSL_CTX ---
	SSL_CTX_free :: proc(ctx: SSL_CTX) ---
	SSL_new :: proc(ctx: SSL_CTX) -> SSL ---
	SSL_free :: proc(ssl: SSL) ---
	SSL_shutdown :: proc(ssl: SSL) -> c.int ---
	SSL_set_fd :: proc(ssl: SSL, fd: c.int) -> c.int ---
	SSL_read :: proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int ---
	SSL_write :: proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int ---
	SSL_get0_alpn_selected :: proc(ssl: SSL, out_data: ^[^]u8, out_len: ^c.uint) ---
	SSL_add_application_settings :: proc(ssl: SSL, proto: [^]u8, proto_len: c.size_t, settings: [^]u8, settings_len: c.size_t) -> c.int ---
	ERR_clear_error :: proc() ---
	SSL_CTX_use_certificate_chain_file :: proc(ctx: SSL_CTX, file: cstring) -> c.int ---
	SSL_CTX_use_PrivateKey_file :: proc(ctx: SSL_CTX, file: cstring, type: c.int) -> c.int ---
	SSL_CTX_set_alpn_select_cb :: proc(ctx: SSL_CTX, cb: Alpn_Select_Proc, arg: rawptr) ---
	SSL_accept :: proc(ssl: SSL) -> c.int ---
	SSL_session_reused :: proc(ssl: SSL) -> c.int ---
	SSL_has_application_settings :: proc(ssl: SSL) -> c.int ---
	SSL_get0_peer_application_settings :: proc(ssl: SSL, out_data: ^[^]u8, out_len: ^c.size_t) ---
}

@(private = "file")
On_Begin_Headers_Proc :: #type proc "c" (session: ^nghttp2_session, frame: ^nghttp2_frame_hd, user_data: rawptr) -> c.int

foreign import nghttp2_server "../../.deps/nghttp2/lib/libnghttp2.a"

@(private = "file")
nghttp2_option :: struct {}

@(default_calling_convention = "c", private = "file")
foreign nghttp2_server {
	nghttp2_option_new :: proc(option_ptr: ^^nghttp2_option) -> c.int ---
	nghttp2_option_del :: proc(option: ^nghttp2_option) ---
	nghttp2_option_set_no_http_messaging :: proc(option: ^nghttp2_option, val: c.int) ---
	nghttp2_session_server_new2 :: proc(session_ptr: ^^nghttp2_session, callbacks: ^nghttp2_session_callbacks, user_data: rawptr, option: ^nghttp2_option) -> c.int ---
	nghttp2_submit_response :: proc(session: ^nghttp2_session, stream_id: i32, nva: [^]nghttp2_nv, nvlen: c.size_t, data_prd: ^nghttp2_data_provider) -> c.int ---
	nghttp2_submit_headers :: proc(session: ^nghttp2_session, flags: u8, stream_id: i32, pri_spec: rawptr, nva: [^]nghttp2_nv, nvlen: c.size_t, stream_user_data: rawptr) -> i32 ---
	nghttp2_submit_rst_stream :: proc(session: ^nghttp2_session, flags: u8, stream_id: i32, error_code: u32) -> c.int ---
	nghttp2_submit_goaway :: proc(session: ^nghttp2_session, flags: u8, last_stream_id: i32, error_code: u32, opaque_data: [^]u8, opaque_data_len: c.size_t) -> c.int ---
}

@(private = "file")
H2_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	thread:   ^thread.Thread,
	ctx:      SSL_CTX,
	// The ALPN protocol the server selects when the client offers it.
	alpn:     string,
	// Skip nghttp2's HTTP messaging checks, which reset a stream carrying a
	// connection-specific field or a Content-Length its DATA does not match. Only the
	// test that pins those fields' absence turns it off, so it can name the one that
	// reached the server; every other test keeps the checks as a strict peer would.
	lax:      bool,
	// ALPS as the last h2 connection negotiated it: whether the client took it, and
	// the value it sent (the server offers ALPS for h2, with an empty value of its own).
	alps:     bool,
	alps_hex: [256]byte,
	alps_len: int,
	// Whether the last connection resumed a TLS session, and how many were accepted: the
	// count is written after the flag, so a test that reads it first sees that flag.
	resumed:  bool,
	accepted: int,
	// How an HTTP/1.1 reply's body ends: at its Content-Length, or with the connection —
	// with a close_notify before it, or the TCP close alone.
	h1_end:   enum {
		Length,
		Close_Notify,
		Bare_Close,
	},
}

// One HTTP/2 connection's server state; one request stream at a time is all the client
// opens.
@(private = "file")
Srv_Conn :: struct {
	session:   ^nghttp2_session,
	stream:    i32,
	path:      [dynamic]byte,
	// The request's fields as they arrived, `name: value\n` each, pseudo-fields first.
	fields:    strings.Builder,
	body:      [dynamic]byte,
	reply:     []byte,
	reply_off: int,
	// Set by a /goaway request: flush, then close the connection.
	hang_up:   bool,
	// How the reply body ends: with END_STREAM, with a reset once it is sent (nghttp2
	// answers TEMPORAL_CALLBACK_FAILURE with RST_STREAM INTERNAL_ERROR), or never
	// (DEFERRED: the stream stays open).
	ending:    enum {
		End_Stream,
		Reset,
		Hold,
	},
}

// trust_test_ca points BoringSSL's default verify paths at the test CA before the first
// https fetch of this process builds pkg/tls's shared context. An init proc, so it runs
// before the test runner starts its threads: setenv beside another thread's getenv is a
// data race in glibc, and a test that set it on first use did so while the package's
// other tests ran on sibling threads. #+test above is what keeps it out of lava: a
// _test.odin name does not, and lava then started by replacing the operator's trust store.
@(init, private = "file")
trust_test_ca :: proc "contextless" () {
	posix.setenv("SSL_CERT_FILE", TEST_CA, true)
}

@(private = "file")
keep :: proc(resp: Response, user_data: rawptr) {
	(cast(^Response)user_data)^ = resp
}

@(private = "file")
run_fetch :: proc(req: Request) -> (resp: Response, err: Error) {
	loop: eventloop.Loop
	eventloop.init(&loop, real_time = true)
	err = fetch(&loop, req, keep, &resp)
	eventloop.run(&loop)
	eventloop.destroy(&loop)
	return
}

@(private = "file")
h2_server_start :: proc(t: ^testing.T, alpn := "h2", lax := false) -> (s: ^H2_Server, ok: bool) {
	s = new(H2_Server, runtime.heap_allocator())
	s.alpn = alpn
	s.lax = lax
	s.ctx = SSL_CTX_new(TLS_method())

	if !testing.expect(t, s.ctx != nil, "SSL_CTX_new") ||
	   !testing.expect(t, SSL_CTX_use_certificate_chain_file(s.ctx, TEST_CERT) == 1, "server certificate") ||
	   !testing.expect(t, SSL_CTX_use_PrivateKey_file(s.ctx, TEST_KEY, SSL_FILETYPE_PEM) == 1, "server key") {
		return s, false
	}

	SSL_CTX_set_alpn_select_cb(s.ctx, select_alpn, s)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if !testing.expectf(t, err == nil, "listen: %v", err) {
		return s, false
	}

	endpoint, _ := net.bound_endpoint(listener)
	s.listener, s.port = listener, endpoint.port
	s.thread = thread.create_and_start_with_poly_data(s, h2_serve)
	return s, true
}

@(private = "file")
h2_server_stop :: proc(s: ^H2_Server) {
	if s.thread != nil {
		net.shutdown(s.listener, .Both)
		thread.join(s.thread)
		thread.destroy(s.thread)
		net.close(s.listener)
	}

	if s.ctx != nil {
		SSL_CTX_free(s.ctx)
	}

	free(s, runtime.heap_allocator())
}

@(private = "file")
select_alpn :: proc "c" (
	ssl: SSL,
	out: ^[^]u8,
	out_len: ^u8,
	input: [^]u8,
	in_len: c.uint,
	arg: rawptr,
) -> c.int {
	s := cast(^H2_Server)arg
	list := input[:in_len]
	for i := 0; i < len(list); {
		n := int(list[i])

		if string(list[i + 1:i + 1 + n]) == s.alpn {
			out^ = raw_data(list[i + 1:])
			out_len^ = u8(n)

			if s.alpn == "h2" {
				SSL_add_application_settings(ssl, raw_data(list[i + 1:]), 2, nil, 0)
			}

			return SSL_TLSEXT_ERR_OK
		}

		i += 1 + n
	}

	return SSL_TLSEXT_ERR_NOACK
}

@(private = "file")
h2_serve :: proc(s: ^H2_Server) {
	for {
		client, _, err := net.accept_tcp(s.listener)

		if err != nil {
			return
		}

		serve_conn(s, client)
		net.close(client)
	}
}

@(private = "file")
ssl_write_all :: proc(ssl: SSL, data: []byte) -> bool {
	for off := 0; off < len(data); {
		n := SSL_write(ssl, raw_data(data[off:]), c.int(len(data) - off))

		if n <= 0 {
			return false
		}

		off += int(n)
	}

	return true
}

@(private = "file")
serve_conn :: proc(s: ^H2_Server, client: net.TCP_Socket) {
	ssl := SSL_new(s.ctx)
	defer SSL_free(ssl)
	SSL_set_fd(ssl, c.int(client))

	if SSL_accept(ssl) != 1 {
		ERR_clear_error()
		return
	}

	s.resumed = SSL_session_reused(ssl) == 1
	sync.atomic_add(&s.accepted, 1)
	buf: [16 * 1024]byte
	s.alps = SSL_has_application_settings(ssl) == 1

	if s.alps {
		data: [^]u8
		n: c.size_t
		SSL_get0_peer_application_settings(ssl, &data, &n)
		sb := strings.builder_from_bytes(s.alps_hex[:])
		for b in data[:min(int(n), len(s.alps_hex) / 2)] {
			fmt.sbprintf(&sb, "%02x", b)
		}

		s.alps_len = strings.builder_len(sb)
	}

	alpn: [^]u8
	alpn_len: c.uint
	SSL_get0_alpn_selected(ssl, &alpn, &alpn_len)

	if string(alpn[:alpn_len]) != "h2" {
		// HTTP/1.1: read the head, answer, close.
		n := 0
		for !strings.contains(string(buf[:n]), "\r\n\r\n") {
			got := SSL_read(ssl, raw_data(buf[n:]), c.int(len(buf) - n))

			if got <= 0 {
				return
			}

			n += int(got)
		}

		if s.h1_end == .Length {
			ssl_write_all(ssl, transmute([]byte)string("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello h1.1\n"))
			return
		}

		ssl_write_all(ssl, transmute([]byte)string("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nhello h1.1\n"))

		if s.h1_end == .Close_Notify {
			SSL_shutdown(ssl)
		}

		return
	}

	conn: Srv_Conn
	conn.fields = strings.builder_make()
	defer {
		delete(conn.path)
		strings.builder_destroy(&conn.fields)
		delete(conn.body)
		delete(conn.reply)
	}

	cbs: ^nghttp2_session_callbacks
	nghttp2_session_callbacks_new(&cbs)
	nghttp2_session_callbacks_set_on_header_callback(cbs, srv_on_header)
	nghttp2_session_callbacks_set_on_frame_recv_callback(cbs, srv_on_frame_recv)
	nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cbs, srv_on_data_chunk)
	opt: ^nghttp2_option
	nghttp2_option_new(&opt)
	nghttp2_option_set_no_http_messaging(opt, 1 if s.lax else 0)
	nghttp2_session_server_new2(&conn.session, cbs, &conn, opt)
	nghttp2_option_del(opt)
	nghttp2_session_callbacks_del(cbs)
	defer nghttp2_session_del(conn.session)
	nghttp2_submit_settings(conn.session, NGHTTP2_FLAG_NONE, nil, 0)
	out := make([dynamic]byte)
	defer delete(out)
	for {
		clear(&out)

		if !h2_output(&H2_Conn{session = conn.session}, &out) || !ssl_write_all(ssl, out[:]) || conn.hang_up {
			return
		}

		got := SSL_read(ssl, raw_data(buf[:]), len(buf))

		if got <= 0 || nghttp2_session_mem_recv(conn.session, raw_data(buf[:]), c.size_t(got)) < 0 {
			return
		}
	}
}

@(private = "file")
srv_on_header :: proc "c" (
	session: ^nghttp2_session,
	frame: ^nghttp2_frame_hd,
	name: [^]u8,
	namelen: c.size_t,
	value: [^]u8,
	valuelen: c.size_t,
	flags: u8,
	user_data: rawptr,
) -> c.int {
	context = runtime.default_context()
	conn := cast(^Srv_Conn)user_data
	n, v := string(name[:namelen]), string(value[:valuelen])
	conn.stream = frame.stream_id

	if n == ":path" {
		append(&conn.path, v)
	}

	fmt.sbprintf(&conn.fields, "%s: %s\n", n, v)
	return 0
}

@(private = "file")
srv_on_data_chunk :: proc "c" (
	session: ^nghttp2_session,
	flags: u8,
	stream_id: i32,
	data: [^]u8,
	size: c.size_t,
	user_data: rawptr,
) -> c.int {
	context = runtime.default_context()
	conn := cast(^Srv_Conn)user_data
	append(&conn.body, ..data[:size])
	return 0
}

// srv_on_frame_recv answers a request once its last frame (END_STREAM) is in.
@(private = "file")
srv_on_frame_recv :: proc "c" (session: ^nghttp2_session, frame: ^nghttp2_frame_hd, user_data: rawptr) -> c.int {
	context = runtime.default_context()
	conn := cast(^Srv_Conn)user_data

	if frame.stream_id == 0 || frame.flags & 0x01 == 0 || (frame.type != 0 && frame.type != NGHTTP2_HEADERS) {
		return 0
	}

	nv :: proc(name, value: string) -> nghttp2_nv {
		return {raw_data(name), raw_data(value), len(name), len(value), 0}
	}

	reply :: proc(conn: ^Srv_Conn, status: string, body: []byte, extra: ..nghttp2_nv) {
		fields := make([dynamic]nghttp2_nv, context.temp_allocator)
		append(&fields, nv(":status", status))
		append(&fields, ..extra)
		delete(conn.reply)
		conn.reply, conn.reply_off = body, 0
		conn.ending = .End_Stream
		prd := nghttp2_data_provider {
			source = {ptr = conn},
			read_callback = srv_read_reply,
		}
		nghttp2_submit_response(conn.session, conn.stream, raw_data(fields), len(fields), &prd if len(body) > 0 else nil)
	}

	path := string(conn.path[:])
	switch path {
	case "/redirect":
		reply(conn, "302", nil, nv("location", "/headers"), nv("set-cookie", "r=1"))
	case "/headers":
		reply(conn, "200", transmute([]byte)strings.clone(strings.to_string(conn.fields)))
	case "/echo":
		reply(conn, "200", transmute([]byte)strings.clone(string(conn.body[:])))
	case "/big":
		big := make([]byte, BIG_BODY)
		for &b, i in big {
			b = byte('a' + i % 26)
		}

		reply(conn, "200", big)
	case "/early":
		hints := [?]nghttp2_nv{nv(":status", "103"), nv("link", "</style.css>; rel=preload")}
		nghttp2_submit_headers(conn.session, 0, conn.stream, nil, raw_data(hints[:]), len(hints), nil)
		reply(conn, "200", transmute([]byte)strings.clone("after hints"), nv("x-final", "1"))
	case "/rst":
		nghttp2_submit_rst_stream(conn.session, 0, conn.stream, 2) // INTERNAL_ERROR
	case "/goaway":
		nghttp2_submit_goaway(conn.session, 0, 0, 1, nil, 0) // PROTOCOL_ERROR, nothing processed
		conn.hang_up = true
	case "/rst-mid":
		// The head and part of the body, then RST_STREAM.
		reply(conn, "200", transmute([]byte)strings.clone("partial"))
		conn.ending = .Reset
	case "/goaway-mid":
		// The head, then an error GOAWAY that counts the stream as processed, then the
		// connection closes: the server declared it dead mid-response.
		reply(conn, "200", transmute([]byte)strings.clone("partial"))
		conn.ending = .Hold
		nghttp2_submit_goaway(conn.session, 0, conn.stream, 1, nil, 0)
		conn.hang_up = true
	case:
		reply(conn, "404", nil)
	}

	// The next request on this connection (none, today) starts its fields afresh.
	clear(&conn.path)
	strings.builder_reset(&conn.fields)
	clear(&conn.body)
	return 0
}

@(private = "file")
srv_read_reply :: proc "c" (
	session: ^nghttp2_session,
	stream_id: i32,
	buf: [^]u8,
	length: c.size_t,
	data_flags: ^u32,
	source: ^nghttp2_data_source,
	user_data: rawptr,
) -> int {
	conn := cast(^Srv_Conn)source.ptr

	if conn.reply_off == len(conn.reply) {
		switch conn.ending {
		case .Reset:
			return -521 // NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE
		case .Hold:
			return -508 // NGHTTP2_ERR_DEFERRED
		case .End_Stream:
		}
	}

	n := min(int(length), len(conn.reply) - conn.reply_off)
	runtime.mem_copy_non_overlapping(buf, raw_data(conn.reply[conn.reply_off:]), n)
	conn.reply_off += n

	if conn.reply_off == len(conn.reply) && conn.ending == .End_Stream {
		data_flags^ |= NGHTTP2_DATA_FLAG_EOF
	}

	return n
}

// A redirect, the cookie it sets, and the request as the server saw it on the wire: the
// pseudo-fields in the profile's order, :authority from the URL, the caller's own field
// first after them, the Cookie the jar now holds, lowercase names, and none of RFC 9113
// §8.2.2's connection-specific fields from the caller — Connection, which request_fields
// drops for HTTP/1.1 too, and the four it drops for HTTP/2 only (Transfer-Encoding, the
// fifth, never gets that far: request_is_valid refuses it). The profile's own fields,
// their order and values are request_headers_match_chrome_158's, against the recording
// (tests/headers/chrome-158-linux.h2.json, which carries none of these); it does not
// cover a caller's `TE: trailers`, the one TE value §8.2.2 allows, so this sends `gzip`.
@(test)
h2_fetch_follows_a_redirect_with_its_cookie :: proc(t: ^testing.T) {
	// lax: a strict server resets the stream, and the fetch could then only say it failed.
	s, ok := h2_server_start(t, lax = true)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	shared: net_session.Session
	net_session.init(&shared)
	defer net_session.destroy(&shared)
	url := fmt.tprintf("https://127.0.0.1:%d/redirect", s.port)
	caller := []Header {
		{"X-Test", "1"},
		{"Connection", "keep-alive"},
		{"Keep-Alive", "timeout=5"},
		{"Proxy-Connection", "keep-alive"},
		{"Upgrade", "websocket"},
		{"TE", "gzip"},
	}
	resp, err := run_fetch({url = url, session = &shared, headers = caller})
	defer response_destroy(&resp)
	testing.expect_value(t, err, Error.None)

	if !testing.expectf(t, resp.error == .None, "fetch: %v", resp.error) {
		return
	}

	testing.expect_value(t, resp.status, 200)
	testing.expect_value(t, resp.redirects, 1)
	testing.expect_value(t, resp.url, fmt.tprintf("https://127.0.0.1:%d/headers", s.port))
	seen := string(resp.body[:])
	head := fmt.tprintf(":method: GET\n:authority: 127.0.0.1:%d\n:scheme: https\n:path: /headers\nx-test: 1\n", s.port)
	testing.expectf(t, strings.has_prefix(seen, head), "the request opened with\n%s\nnot\n%s", seen, head)
	testing.expectf(t, strings.contains(seen, "\ncookie: r=1\n"), "the redirect's cookie is missing:\n%s", seen)
	for line in strings.split_lines_iterator(&seen) {
		name := line[:strings.index_byte(line, ':') if line[0] != ':' else strings.index_byte(line[1:], ':') + 1]
		testing.expectf(t, name == strings.to_lower(name, context.temp_allocator), "%q went out with uppercase", name)

		for c in caller[1:] {
			testing.expectf(t, !strings.equal_fold(name, c.name), "connection-specific %q reached the server", name)
		}
	}
}

// ALPS, which only a server that negotiates it sees: Larva takes it for h2 and sends
// Chrome's recorded value (tests/h2/chrome-158-linux.alps.hex, scripts/record-alps).
@(test)
h2_alps_sends_chromes_value :: proc(t: ^testing.T) {
	CHROME_158_ALPS_HEX :: #load("../../tests/h2/chrome-158-linux.alps.hex", string)

	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	resp, _ := run_fetch({url = fmt.tprintf("https://127.0.0.1:%d/headers", s.port)})
	defer response_destroy(&resp)
	testing.expect_value(t, resp.error, Error.None)
	testing.expect(t, s.alps, "ALPS was not negotiated")
	testing.expect_value(t, string(s.alps_hex[:s.alps_len]), strings.trim_space(CHROME_158_ALPS_HEX))
}

// A POST body larger than the server's initial window goes out whole, as the server's
// WINDOW_UPDATEs reopen it; a response larger than the stream window Larva advertises
// comes in whole, because Larva sends WINDOW_UPDATE as it takes the data in.
@(test)
h2_fetch_moves_bodies_past_the_flow_control_windows :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	body := make([]byte, POST_BODY)
	defer delete(body)
	for &b, i in body {
		b = byte(i * 7)
	}

	resp, err := run_fetch({method = "POST", url = fmt.tprintf("https://127.0.0.1:%d/echo", s.port), body = body, timeout_ms = 10_000})
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, resp.error == .None && bytes.equal(resp.body[:], body), "POST echo: %v, %d of %d bytes", resp.error, len(resp.body), len(body))
	response_destroy(&resp)

	resp, err = run_fetch({url = fmt.tprintf("https://127.0.0.1:%d/big", s.port), timeout_ms = 10_000})
	defer response_destroy(&resp)
	testing.expect_value(t, err, Error.None)

	if !testing.expectf(t, resp.error == .None, "GET /big: %v", resp.error) {
		return
	}

	testing.expect_value(t, len(resp.body), BIG_BODY)
	intact := len(resp.body) == BIG_BODY
	for b, i in resp.body {
		if b != byte('a' + i % 26) {
			intact = false
			break
		}
	}

	testing.expect(t, intact, "the 8 MiB body arrived altered")
}

// An interim 103 is not the response: its fields are dropped and the final one's kept.
@(test)
h2_fetch_skips_an_interim_response :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	resp, _ := run_fetch({url = fmt.tprintf("https://127.0.0.1:%d/early", s.port)})
	defer response_destroy(&resp)
	testing.expect_value(t, resp.error, Error.None)
	testing.expect_value(t, resp.status, 200)
	testing.expect_value(t, string(resp.body[:]), "after hints")
	_, has_link := header(&resp, "link")
	final, has_final := header(&resp, "x-final")
	testing.expect(t, !has_link, "the 103's Link field leaked into the final response")
	testing.expect(t, has_final && final == "1", "the final response's field is missing")
}

// RST_STREAM and an error GOAWAY end the fetch with .HTTP2 and nothing of a response:
// before the response head (/rst; /goaway, which refuses the stream) and after it, with
// part of the body in (/rst-mid; /goaway-mid, whose GOAWAY counts the stream as
// processed, so only the GOAWAY's error code says the body will not complete).
@(test)
h2_reset_and_goaway_fail_the_fetch :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	for path in ([]string{"/rst", "/goaway", "/rst-mid", "/goaway-mid"}) {
		resp, _ := run_fetch({url = fmt.tprintf("https://127.0.0.1:%d%s", s.port, path), timeout_ms = 5_000})
		testing.expectf(t, resp.error == .HTTP2, "%s: want HTTP2, got %v", path, resp.error)
		testing.expectf(t, resp.status == 0 && len(resp.body) == 0, "%s: a failed fetch kept a response", path)
		response_destroy(&resp)
	}
}

// A server that picks http/1.1 from the offered list gets HTTP/1.1.
@(test)
h2_offered_but_http11_selected_speaks_http11 :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t, "http/1.1")
	defer h2_server_stop(s)

	if !ok {
		return
	}

	resp, _ := run_fetch({url = fmt.tprintf("https://127.0.0.1:%d/", s.port)})
	defer response_destroy(&resp)
	testing.expect_value(t, resp.error, Error.None)
	testing.expect_value(t, string(resp.body[:]), "hello h1.1\n")
}

// Through an http proxy: CONNECT, then TLS and ALPN inside the tunnel, then HTTP/2, the
// layers above the transport unchanged. The origin is on loopback and reachable directly,
// so an HTTP/2 answer alone proves nothing about the proxy: the tunnel records the CONNECT
// line it was sent and the bytes it relayed, and both are read after the join (the join
// is what orders the thread's writes before the reads).
@(test)
h2_fetch_through_a_connect_tunnel :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	tunnel: Tunnel

	if !tunnel_start(t, &tunnel) {
		return
	}

	resp, _ := run_fetch(
		{url = fmt.tprintf("https://127.0.0.1:%d/headers", s.port), proxy_override = tunnel.proxy, timeout_ms = 5_000},
	)
	defer response_destroy(&resp)
	// The fetch's loop is gone, so its connection is closed and the relay has returned;
	// a tunnel that was never used is still in accept, which the shutdown ends.
	tunnel_stop(&tunnel)

	testing.expectf(
		t,
		tunnel.to_origin > 0 && tunnel.to_client > 0,
		"the tunnel relayed %d byte(s) to the origin and %d back: the fetch went around it",
		tunnel.to_origin,
		tunnel.to_client,
	)
	testing.expect_value(
		t,
		string(tunnel.connect[:tunnel.connect_len]),
		fmt.tprintf("CONNECT 127.0.0.1:%d HTTP/1.1", s.port),
	)

	if !testing.expectf(t, resp.error == .None, "fetch through the tunnel: %v", resp.error) {
		return
	}

	testing.expect(t, strings.has_prefix(string(resp.body[:]), ":method: GET\n"), "the request did not arrive as HTTP/2")
}

// A TLS session a request was issued is resumed by the same Larva session's next request
// to that host and by nothing else (docs/LARVA.md decision 3): not another session's, not
// a sessionless request's, and not one that goes through a proxy of its own — which does
// not leave its own behind either. A server that issues tickets is the witness: it says
// whether each handshake resumed.
@(test)
tls_sessions_stay_in_their_session :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	// localhost, not 127.0.0.1: an IP literal has no SNI, and nothing is cached for it.
	// On the heap: each loop's tick frees the temp arena.
	url := fmt.aprintf("https://localhost:%d/headers", s.port)
	defer delete(url)
	a, b, c: net_session.Session
	for session in ([]^net_session.Session{&a, &b, &c}) {
		net_session.init(session)
	}
	defer for session in ([]^net_session.Session{&a, &b, &c}) {
		net_session.destroy(session)
	}

	Step :: struct {
		what:     string,
		session:  ^net_session.Session,
		override: bool,
		resumed:  bool,
	}
	steps := [?]Step {
		{"a's first request", &a, false, false},
		{"a's second request", &a, false, true},
		{"another session's request", &b, false, false},
		{"a sessionless request", nil, false, false},
		{"another sessionless request", nil, false, false},
		{"a's request through a proxy of its own", &a, true, false},
		{"c's first request, through a proxy of its own", &c, true, false},
		{"c's next request, direct", &c, false, false},
	}

	for step, i in steps {
		req := Request {
			url        = url,
			session    = step.session,
			timeout_ms = 5_000,
		}
		tunnel: Tunnel

		if step.override {
			if !tunnel_start(t, &tunnel) {
				return
			}

			req.proxy_override = tunnel.proxy
		}

		resp, err := run_fetch(req)
		testing.expectf(t, err == .None && resp.error == .None, "%s: %v, %v", step.what, err, resp.error)
		response_destroy(&resp)
		testing.expect_value(t, sync.atomic_load(&s.accepted), i + 1)
		testing.expectf(t, s.resumed == step.resumed, "%s: resumed=%v", step.what, s.resumed)

		if step.override {
			tunnel_stop(&tunnel)
		}
	}
}

// The certificate is checked against the URL's host, not against what the socket is
// connected to: the proxy here is at 127.0.0.1, which the origin's certificate is for. What
// a mismatch is, and that it is refused, is pkg/tls's (verify_test.odin).
@(test)
tls_verifies_the_url_host_through_a_tunnel :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t)
	defer h2_server_stop(s)

	if !ok {
		return
	}

	Case :: struct {
		host: string,
		want: Error,
	}
	for tc in ([]Case{{"localhost", .None}, {"other.larva.test", .TLS}}) {
		tunnel: Tunnel

		if !tunnel_start(t, &tunnel) {
			return
		}

		resp, _ := run_fetch(
			{url = fmt.tprintf("https://%s:%d/headers", tc.host, s.port), proxy_override = tunnel.proxy, timeout_ms = 5_000},
		)
		defer response_destroy(&resp)
		tunnel_stop(&tunnel)
		// Bytes both ways: the refusal, like the answer, is the TLS layer's.
		testing.expectf(
			t,
			tunnel.to_origin > 0 && tunnel.to_client > 0,
			"https://%s: no TLS through the tunnel (%v)",
			tc.host,
			resp.error,
		)
		testing.expectf(t, resp.error == tc.want, "https://%s: want %v, got %v", tc.host, tc.want, resp.error)
	}
}

// Tunnel is a CONNECT proxy for one connection, on a thread of its own, and what that
// connection did. The thread alone writes the latter; a test reads it after tunnel_stop.
@(private = "file")
Tunnel :: struct {
	listener:    net.TCP_Socket,
	thread:      ^thread.Thread,
	proxy:       proxy.Proxy,
	// The request line of the CONNECT head, without its CRLF.
	connect:     [128]byte,
	connect_len: int,
	// Bytes copied each way once the tunnel was up.
	to_origin:   int,
	to_client:   int,
}

@(private = "file")
tunnel_start :: proc(t: ^testing.T, tunnel: ^Tunnel) -> bool {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if !testing.expectf(t, err == nil, "listen: %v", err) {
		return false
	}

	endpoint, _ := net.bound_endpoint(listener)
	parsed: bool
	tunnel.listener = listener
	tunnel.thread = thread.create_and_start_with_poly_data(tunnel, serve_one_tunnel)
	tunnel.proxy, parsed = proxy.parse(fmt.tprintf("http://127.0.0.1:%d", endpoint.port))
	return testing.expect(t, parsed, "proxy.parse")
}

@(private = "file")
tunnel_stop :: proc(tunnel: ^Tunnel) {
	net.shutdown(tunnel.listener, .Both)
	thread.join(tunnel.thread)
	thread.destroy(tunnel.thread)
	net.close(tunnel.listener)
	proxy.destroy(&tunnel.proxy)
}

// serve_one_tunnel is a CONNECT proxy for one connection: it reads the CONNECT head,
// connects to its target, answers 200 and copies bytes both ways until either side
// closes.
@(private = "file")
serve_one_tunnel :: proc(tunnel: ^Tunnel) {
	client, _, err := net.accept_tcp(tunnel.listener)

	if err != nil {
		return
	}

	defer net.close(client)
	head: [1024]byte
	n := 0
	for !strings.contains(string(head[:n]), "\r\n\r\n") {
		got, recv_err := net.recv_tcp(client, head[n:])

		if recv_err != nil || got == 0 {
			return
		}

		n += got
	}

	// "CONNECT 127.0.0.1:<port> HTTP/1.1"
	line := strings.truncate_to_byte(string(head[:n]), '\r')
	tunnel.connect_len = copy(tunnel.connect[:], line)
	authority := strings.split(line, " ", context.temp_allocator)[1]
	// Every name is this machine's: a test may ask for a host that resolves nowhere.
	port := authority[strings.last_index_byte(authority, ':') + 1:]
	ep, ep_ok := net.parse_endpoint(fmt.tprintf("127.0.0.1:%s", port))

	if !ep_ok {
		return
	}

	upstream, dial_err := net.dial_tcp(ep)

	if dial_err != nil {
		return
	}

	defer net.close(upstream)
	net.send_tcp(client, transmute([]byte)string("HTTP/1.1 200 Connection established\r\n\r\n"))
	fds := [2]posix.pollfd{{fd = posix.FD(client), events = {.IN}}, {fd = posix.FD(upstream), events = {.IN}}}
	buf: [16 * 1024]byte
	for {
		if posix.poll(raw_data(fds[:]), 2, -1) < 0 {
			return
		}

		for i in 0 ..< 2 {
			if fds[i].revents == {} {
				continue
			}

			from := client if i == 0 else upstream
			to := upstream if i == 0 else client
			got, recv_err := net.recv_tcp(from, buf[:])

			if recv_err != nil || got == 0 {
				return
			}

			if _, send_err := net.send_tcp(to, buf[:got]); send_err != nil {
				return
			}

			if i == 0 {
				tunnel.to_origin += got
			} else {
				tunnel.to_client += got
			}
		}
	}
}

// A body framed by the connection's end is whole only when the end is the server's: a
// close_notify. A TCP close alone is what anyone on the path can forge to cut the body
// short, so it is a failure, not a shorter document.
@(test)
tls_body_to_close_ends_with_a_close_notify :: proc(t: ^testing.T) {
	s, ok := h2_server_start(t, "http/1.1")
	defer h2_server_stop(s)

	if !ok {
		return
	}

	url := fmt.aprintf("https://localhost:%d/", s.port)
	defer delete(url)

	s.h1_end = .Close_Notify
	whole, whole_err := run_fetch({url = url})
	defer response_destroy(&whole)
	testing.expectf(t, whole_err == .None && whole.error == .None, "close_notify: %v %v", whole_err, whole.error)
	testing.expectf(t, string(whole.body[:]) == "hello h1.1\n", "close_notify: body %q", string(whole.body[:]))

	s.h1_end = .Bare_Close
	cut, cut_err := run_fetch({url = url})
	defer response_destroy(&cut)
	testing.expectf(t, cut_err == .None && cut.error == .TLS, "bare close: want TLS, got %v %v", cut_err, cut.error)
}
