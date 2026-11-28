#+build linux
package larva_http

import "base:runtime"
import "core:c"
import "core:strings"
import profile "lava:pkg/profile"

// HTTP/2 for pkg/http (#7): the framing, HPACK and flow control are nghttp2's, driven
// from transfer_linux.odin's own socket and TLS code — nghttp2 never touches the fd. The
// transport hands it decrypted bytes (h2_recv) and writes what it produces (h2_output);
// the callbacks below only record what arrived, so nothing a callback does can free
// the session out from under nghttp2. The transfer acts on the record once
// nghttp2_session_mem_recv has returned.
//
// Reuse verdict (CLAUDE.md §2): no HTTP/2, HPACK or HPACK Huffman code in-repo, in the
// pinned SDK's core: or vendor: (the Huffman decoders in core:compress/deflate and
// core:image/jpeg are private to their formats and use other code tables), and none in
// an already-linked C library (BoringSSL has none). nghttp2 is what docs/LARVA.md
// decision 3 names: MIT, the library curl links, fuzzed upstream (OSS-Fuzz), and
// I/O-agnostic, so it
// sits behind our loop and TLS without a thread of its own. Every wire knob the Chrome
// fingerprint needs is an argument: SETTINGS go out in the order given, the connection
// window by nghttp2_session_set_local_window_size, the pseudo-header order is the order
// of the nv array, and the HEADERS priority is the pri_spec. A hand-rolled stack would
// be ~1500 lines of remote-parsed format (HPACK's dynamic table and Huffman, CONTINUATION,
// flow control) for no fingerprint it could set that nghttp2 cannot.
//
// Linked statically from a pinned release (scripts/build-nghttp2.sh, v1.64.0), never the
// distro's: nghttp2 v1.65.0 stopped sending RFC 7540 priority on HEADERS, which Chrome
// 158 still sends, so a system libnghttp2 would make the fingerprint a property of the
// build host. CI's ubuntu-latest has such a release; the script says why 1.64 is the pin.
//
// nghttp2 allocates through libc malloc, as BoringSSL does for the SSL beside it: its
// memory never reaches a caller's allocator, and nghttp2_session_del is the one release,
// paired with h2_open in h2_close. Everything Odin-side — the response's headers and
// body — goes through the Response's allocator.
//
// MVP limits, each a stage-2 item (docs/LARVA.md decision 3): one stream per connection
// and the connection closed with the transfer (no multiplexing, no pool); a stream the
// server refuses (REFUSED_STREAM, or a GOAWAY below it) fails rather than being retried
// on a new connection as Chrome would; no server push (refused by ENABLE_PUSH 0) and no
// h2c (cleartext http:// stays HTTP/1.1, as in Chrome).
foreign import nghttp2 "../../.deps/nghttp2/lib/libnghttp2.a"

@(private)
NGHTTP2_HEADERS :: 0x01
@(private)
NGHTTP2_GOAWAY :: 0x07
@(private)
NGHTTP2_FLAG_NONE :: 0
@(private)
NGHTTP2_DATA_FLAG_EOF :: 0x01
@(private)
NGHTTP2_ERR_CALLBACK_FAILURE :: -902
@(private)
NGHTTP2_HCAT_RESPONSE :: 1
@(private)
NGHTTP2_HCAT_HEADERS :: 3
// RFC 9113 §6.5.2: HPACK's per-entry overhead, which MAX_HEADER_LIST_SIZE counts too.
@(private = "file")
HPACK_ENTRY_OVERHEAD :: 32

@(private)
nghttp2_session :: struct {}
@(private)
nghttp2_session_callbacks :: struct {}

// nghttp2_nv: one header field. nghttp2 copies name and value on submit (no
// NGHTTP2_NV_FLAG_NO_COPY_*), so the arrays may be temporary.
@(private)
nghttp2_nv :: struct {
	name:     [^]u8,
	value:    [^]u8,
	namelen:  c.size_t,
	valuelen: c.size_t,
	flags:    u8,
}

@(private)
nghttp2_priority_spec :: struct {
	stream_id: i32,
	weight:    i32,
	exclusive: u8,
}

@(private)
nghttp2_settings_entry :: struct {
	settings_id: i32,
	value:       u32,
}

// nghttp2_frame is a C union whose every member starts with this header; the members
// read here are declared as their own structs and reached by a cast.
@(private)
nghttp2_frame_hd :: struct {
	length:    c.size_t,
	stream_id: i32,
	type:      u8,
	flags:     u8,
	reserved:  u8,
}

@(private)
nghttp2_headers :: struct {
	hd:       nghttp2_frame_hd,
	padlen:   c.size_t,
	pri_spec: nghttp2_priority_spec,
	nva:      [^]nghttp2_nv,
	nvlen:    c.size_t,
	cat:      c.int,
}

@(private)
nghttp2_goaway :: struct {
	hd:              nghttp2_frame_hd,
	last_stream_id:  i32,
	error_code:      u32,
	opaque_data:     [^]u8,
	opaque_data_len: c.size_t,
	reserved:        u8,
}

@(private)
nghttp2_data_source :: struct #raw_union {
	fd:  c.int,
	ptr: rawptr,
}

@(private)
nghttp2_data_source_read_callback :: #type proc "c" (
	session: ^nghttp2_session,
	stream_id: i32,
	buf: [^]u8,
	length: c.size_t,
	data_flags: ^u32,
	source: ^nghttp2_data_source,
	user_data: rawptr,
) -> int

@(private)
nghttp2_data_provider :: struct {
	source:        nghttp2_data_source,
	read_callback: nghttp2_data_source_read_callback,
}

@(private)
On_Header_Proc :: #type proc "c" (
	session: ^nghttp2_session,
	frame: ^nghttp2_frame_hd,
	name: [^]u8,
	namelen: c.size_t,
	value: [^]u8,
	valuelen: c.size_t,
	flags: u8,
	user_data: rawptr,
) -> c.int
@(private)
On_Frame_Proc :: #type proc "c" (session: ^nghttp2_session, frame: ^nghttp2_frame_hd, user_data: rawptr) -> c.int
@(private)
On_Data_Chunk_Proc :: #type proc "c" (
	session: ^nghttp2_session,
	flags: u8,
	stream_id: i32,
	data: [^]u8,
	len: c.size_t,
	user_data: rawptr,
) -> c.int
@(private)
On_Stream_Close_Proc :: #type proc "c" (
	session: ^nghttp2_session,
	stream_id: i32,
	error_code: u32,
	user_data: rawptr,
) -> c.int

// The ssize_t forms of mem_send/mem_recv: deprecated in favour of the nghttp2_ssize ones
// since 1.60, still in the pinned 1.64 and identical in ABI on Linux (ssize_t and
// nghttp2_ssize are both ptrdiff_t-wide). None of the bindings returns `_Bool` (§4 FFI
// ABI).
@(default_calling_convention = "c")
foreign nghttp2 {
	@(private)
	nghttp2_session_callbacks_new :: proc(callbacks_ptr: ^^nghttp2_session_callbacks) -> c.int ---
	@(private)
	nghttp2_session_callbacks_del :: proc(callbacks: ^nghttp2_session_callbacks) ---
	@(private)
	nghttp2_session_callbacks_set_on_header_callback :: proc(cbs: ^nghttp2_session_callbacks, cb: On_Header_Proc) ---
	@(private)
	nghttp2_session_callbacks_set_on_frame_recv_callback :: proc(cbs: ^nghttp2_session_callbacks, cb: On_Frame_Proc) ---
	@(private)
	nghttp2_session_callbacks_set_on_data_chunk_recv_callback :: proc(cbs: ^nghttp2_session_callbacks, cb: On_Data_Chunk_Proc) ---
	@(private)
	nghttp2_session_callbacks_set_on_stream_close_callback :: proc(cbs: ^nghttp2_session_callbacks, cb: On_Stream_Close_Proc) ---
	@(private)
	nghttp2_session_client_new :: proc(session_ptr: ^^nghttp2_session, callbacks: ^nghttp2_session_callbacks, user_data: rawptr) -> c.int ---
	@(private)
	nghttp2_session_del :: proc(session: ^nghttp2_session) ---
	@(private)
	nghttp2_session_mem_send :: proc(session: ^nghttp2_session, data_ptr: ^[^]u8) -> int ---
	@(private)
	nghttp2_session_mem_recv :: proc(session: ^nghttp2_session, data: [^]u8, inlen: c.size_t) -> int ---
	@(private)
	nghttp2_submit_settings :: proc(session: ^nghttp2_session, flags: u8, iv: [^]nghttp2_settings_entry, niv: c.size_t) -> c.int ---
	@(private)
	nghttp2_session_set_local_window_size :: proc(session: ^nghttp2_session, flags: u8, stream_id: i32, window_size: i32) -> c.int ---
	@(private)
	nghttp2_submit_request :: proc(session: ^nghttp2_session, pri_spec: ^nghttp2_priority_spec, nva: [^]nghttp2_nv, nvlen: c.size_t, data_prd: ^nghttp2_data_provider, stream_user_data: rawptr) -> i32 ---
}

// H2_Conn is one HTTP/2 connection carrying one request. The callbacks fill it; the
// transfer reads it after each h2_recv.
@(private)
H2_Conn :: struct {
	session:    ^nghttp2_session,
	allocator:  runtime.Allocator,
	// Where the final response's headers and body go, owned by the transfer.
	resp:       ^Response,
	max_body:   int,
	stream_id:  i32,
	// The request body, borrowed from the transfer, and how much of it nghttp2 has taken.
	body:       []byte,
	body_off:   int,
	// The current HEADERS block's :status, and the header bytes of every block so far
	// (interim 1xx included), bounded as HTTP/1.1's head is.
	status:     int,
	head_bytes: int,
	// The final (non-1xx) response's HEADERS are complete.
	head_done:  bool,
	// The stream is closed: by END_STREAM both ways (complete), or by a reset.
	closed:     bool,
	// The first failure a callback recorded; .None while all is well.
	err:        Error,
}

// h2_open creates the session and queues the profile's connection preface: SETTINGS,
// then the connection WINDOW_UPDATE (nghttp2 sends the client magic first by itself).
// false when nghttp2 could not allocate; the conn then holds nothing.
//
// Node:
//   n/a — the oracle is Chrome 158's recorded preface (tests/h2/chrome-158-linux.preface.hex);
//   pkg/http/h2_fingerprint_test.odin compares Larva's bytes against it.
@(private)
h2_open :: proc(conn: ^H2_Conn, p: ^profile.H2_Profile) -> bool {
	cbs: ^nghttp2_session_callbacks

	if nghttp2_session_callbacks_new(&cbs) != 0 {
		return false
	}

	nghttp2_session_callbacks_set_on_header_callback(cbs, h2_on_header)
	nghttp2_session_callbacks_set_on_frame_recv_callback(cbs, h2_on_frame_recv)
	nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cbs, h2_on_data_chunk)
	nghttp2_session_callbacks_set_on_stream_close_callback(cbs, h2_on_stream_close)
	// The session copies the callback table.
	rv := nghttp2_session_client_new(&conn.session, cbs, conn)
	nghttp2_session_callbacks_del(cbs)

	if rv != 0 {
		conn.session = nil
		return false
	}

	iv: [16]nghttp2_settings_entry
	n := min(len(p.settings), len(iv))
	for s, i in p.settings[:n] {
		iv[i] = {i32(s.id), s.value}
	}

	if nghttp2_submit_settings(conn.session, NGHTTP2_FLAG_NONE, raw_data(iv[:]), c.size_t(n)) != 0 ||
	   (p.connection_window > 65535 &&
			   nghttp2_session_set_local_window_size(conn.session, NGHTTP2_FLAG_NONE, 0, i32(p.connection_window)) != 0) {
		h2_close(conn)
		return false
	}

	return true
}

// h2_close releases the session. Never from inside an nghttp2 callback.
@(private)
h2_close :: proc(conn: ^H2_Conn) {
	if conn.session != nil {
		nghttp2_session_del(conn.session)
		conn.session = nil
	}
}

// h2_submit queues the request's HEADERS (and DATA, for a body) on a new stream: the
// pseudo-header fields in the profile's order, then the regular fields request_fields
// lists for `rc`. `body` is borrowed until the transfer ends. false when nghttp2 refuses it.
@(private)
h2_submit :: proc(
	conn: ^H2_Conn,
	p: ^profile.H2_Profile,
	method: string,
	url: Url,
	headers: []Header,
	body: []byte,
	cookie: string,
	rc: ^Request_Context,
) -> bool {
	authority_sb := strings.builder_make(context.temp_allocator)
	authority := ""

	// A caller's Host is the authority, as Chrome makes of it; otherwise the URL's.
	if host, ok := find_header(headers, "Host"); ok {
		authority = host
	} else {
		write_host_header(&authority_sb, url)
		authority = strings.to_string(authority_sb)
	}

	fields := make([dynamic]Header, 0, 4 + len(headers) + 24, context.temp_allocator)
	for pseudo in p.pseudo_order {
		switch pseudo {
		case .Method:
			append(&fields, Header{":method", method})
		case .Authority:
			append(&fields, Header{":authority", authority})
		case .Scheme:
			append(&fields, Header{":scheme", "https" if url.https else "http"})
		case .Path:
			append(&fields, Header{":path", url.target})
		}
	}

	request_fields(&fields, method, url, headers, body, cookie, rc, true)
	nva := make([]nghttp2_nv, len(fields), context.temp_allocator)
	for &f, i in fields {
		// RFC 9113 §8.2: field names are lowercase on the wire.
		name := strings.to_lower(f.name, context.temp_allocator)
		nva[i] = {
			name     = raw_data(name),
			value    = raw_data(f.value),
			namelen  = len(name),
			valuelen = len(f.value),
		}
	}

	conn.body, conn.body_off = body, 0
	prd := nghttp2_data_provider {
		source = {ptr = conn},
		read_callback = h2_read_body,
	}
	pri := nghttp2_priority_spec {
		stream_id = i32(p.headers_priority.depends_on),
		weight    = i32(p.headers_priority.weight),
		exclusive = u8(p.headers_priority.exclusive),
	}
	id := nghttp2_submit_request(
		conn.session,
		&pri if p.headers_priority.weight > 0 else nil,
		raw_data(nva),
		len(nva),
		&prd if len(body) > 0 else nil,
		nil,
	)

	if id < 0 {
		return false
	}

	conn.stream_id = id
	return true
}

// h2_output appends every byte nghttp2 has ready to send to `out`. false on a session
// error (nghttp2 then has nothing more to say).
@(private)
h2_output :: proc(conn: ^H2_Conn, out: ^[dynamic]byte) -> bool {
	for {
		data: [^]u8
		n := nghttp2_session_mem_send(conn.session, &data)

		if n < 0 {
			return false
		}

		if n == 0 {
			return true
		}

		append(out, ..data[:n])
	}
}

// h2_recv feeds decrypted bytes to nghttp2, which runs the callbacks. false on a
// connection-level failure, with conn.err saying which; a stream-level one (a reset)
// shows as conn.closed with conn.err set.
@(private)
h2_recv :: proc(conn: ^H2_Conn, data: []byte) -> bool {
	if nghttp2_session_mem_recv(conn.session, raw_data(data), len(data)) < 0 {
		if conn.err == .None {
			conn.err = .HTTP2
		}

		return false
	}

	return true
}

// h2_read_body hands nghttp2 the next slice of the request body; nghttp2 calls it only
// while the peer's flow-control window has room, so a large body goes out as the
// server's WINDOW_UPDATEs come in.
@(private = "file")
h2_read_body :: proc "c" (
	session: ^nghttp2_session,
	stream_id: i32,
	buf: [^]u8,
	length: c.size_t,
	data_flags: ^u32,
	source: ^nghttp2_data_source,
	user_data: rawptr,
) -> int {
	conn := cast(^H2_Conn)user_data
	n := min(int(length), len(conn.body) - conn.body_off)
	runtime.mem_copy_non_overlapping(buf, raw_data(conn.body[conn.body_off:]), n)
	conn.body_off += n

	if conn.body_off == len(conn.body) {
		data_flags^ |= NGHTTP2_DATA_FLAG_EOF
	}

	return n
}

// h2_on_header takes one response field. nghttp2 has already checked it against RFC
// 9113 §8.2 (lowercase name, no connection-specific field, pseudo-fields first); what is
// left is ours: :status, the size bound, and trailers, which are dropped as Chrome drops
// them from what a page sees.
@(private = "file")
h2_on_header :: proc "c" (
	session: ^nghttp2_session,
	frame: ^nghttp2_frame_hd,
	name: [^]u8,
	namelen: c.size_t,
	value: [^]u8,
	valuelen: c.size_t,
	flags: u8,
	user_data: rawptr,
) -> c.int {
	conn := cast(^H2_Conn)user_data
	context = runtime.default_context()

	if frame.type != NGHTTP2_HEADERS || frame.stream_id != conn.stream_id || conn.head_done {
		return 0
	}

	conn.head_bytes += int(namelen) + int(valuelen) + HPACK_ENTRY_OVERHEAD

	if conn.head_bytes > MAX_HEAD_BYTES {
		conn.err = .Head_Too_Large
		return NGHTTP2_ERR_CALLBACK_FAILURE
	}

	n := string(name[:namelen])
	v := string(value[:valuelen])

	if n == ":status" {
		// nghttp2 has checked it is three digits.
		conn.status = int(v[0] - '0') * 100 + int(v[1] - '0') * 10 + int(v[2] - '0')
		return 0
	}

	if len(n) > 0 && n[0] == ':' {
		return 0
	}

	append(
		&conn.resp.headers,
		Header{strings.clone(n, conn.allocator), strings.clone(v, conn.allocator)},
	)
	return 0
}

// h2_on_frame_recv closes a HEADERS block: an interim 1xx one is discarded (its fields
// with it), the first final one completes the head. A GOAWAY carrying an error ends the
// request: the server has declared the connection dead. A graceful one (NO_ERROR) lets
// a stream at or below its last_stream_id finish; nghttp2 closes one above it with
// REFUSED_STREAM itself.
@(private = "file")
h2_on_frame_recv :: proc "c" (session: ^nghttp2_session, frame: ^nghttp2_frame_hd, user_data: rawptr) -> c.int {
	conn := cast(^H2_Conn)user_data
	context = runtime.default_context()

	if frame.type == NGHTTP2_GOAWAY && (cast(^nghttp2_goaway)frame).error_code != 0 && !conn.closed {
		if conn.err == .None {
			conn.err = .HTTP2
		}

		return 0
	}

	if frame.type != NGHTTP2_HEADERS || frame.stream_id != conn.stream_id || conn.head_done {
		return 0
	}

	cat := (cast(^nghttp2_headers)frame).cat

	if cat != NGHTTP2_HCAT_RESPONSE && cat != NGHTTP2_HCAT_HEADERS {
		return 0
	}

	if conn.status >= 200 {
		conn.head_done = true
		return 0
	}

	for &h in conn.resp.headers {
		delete(h.name, conn.allocator)
		delete(h.value, conn.allocator)
	}

	clear(&conn.resp.headers)
	conn.status = 0
	return 0
}

// h2_on_data_chunk appends response body bytes. nghttp2 sends WINDOW_UPDATE for them by
// itself once half a window has been consumed — here, as they arrive, since nothing
// holds them back — which is Chrome's own threshold.
@(private = "file")
h2_on_data_chunk :: proc "c" (
	session: ^nghttp2_session,
	flags: u8,
	stream_id: i32,
	data: [^]u8,
	size: c.size_t,
	user_data: rawptr,
) -> c.int {
	conn := cast(^H2_Conn)user_data
	context = runtime.default_context()

	if stream_id != conn.stream_id {
		return 0
	}

	// Checked before the append: past the cap, growing the buffer would double it.
	if int(size) > conn.max_body - len(conn.resp.body) {
		conn.err = .Body_Too_Large
		return NGHTTP2_ERR_CALLBACK_FAILURE
	}

	append(&conn.resp.body, ..data[:size])
	return 0
}

// h2_on_stream_close records the stream's end. A non-zero code is a reset — the
// server's RST_STREAM, nghttp2's own for a malformed response (a Content-Length the DATA
// does not match, say), or REFUSED_STREAM for a stream a GOAWAY left unprocessed: all
// .HTTP2, Chrome's ERR_HTTP2_* family.
@(private = "file")
h2_on_stream_close :: proc "c" (session: ^nghttp2_session, stream_id: i32, error_code: u32, user_data: rawptr) -> c.int {
	conn := cast(^H2_Conn)user_data

	if stream_id != conn.stream_id {
		return 0
	}

	conn.closed = true

	if error_code != 0 && conn.err == .None {
		conn.err = .HTTP2
	}

	return 0
}
