package larva_http

import "base:runtime"
import "core:strings"
import eventloop "lava:pkg/eventloop"
import cookie "lava:pkg/http/cookie"
import proxy "lava:pkg/http/proxy"
import profile "lava:pkg/profile"
import net_session "lava:pkg/session"

// The Fetch standard's redirect limit.
MAX_REDIRECTS :: 20
DEFAULT_TIMEOUT_MS :: 30_000
// The default client profile's (pkg/profile), so the header and what a page reads off
// navigator.userAgent are one string.
DEFAULT_USER_AGENT :: profile.DEFAULT_USER_AGENT
// A page larger than this is refused rather than buffered: the server picks the size,
// and the timeout alone does not bound memory on a fast link.
DEFAULT_MAX_BODY_BYTES :: 64 * 1024 * 1024
// Status line and headers together.
MAX_HEAD_BYTES :: 64 * 1024

// A set of ASCII bytes, tested with `b in set`; any byte >= 128 is simply not in it.
@(private)
Ascii_Set :: bit_set[byte(0) ..< 128;u128]

// Headers in a Request or Response are owned copies, not views into a parse buffer. The
// response-head parser has its own pair of the same layout (picohttpparser.Header), so
// that only the transport, which parses, links the parser.
Header :: struct {
	name:  string,
	value: string,
}

// What a request fetches; it picks the header set the profile sends (pkg/profile).
Destination :: profile.Destination

// The Fetch standard's request mode, sent as Sec-Fetch-Mode. The zero value is a
// navigation's.
Mode :: enum u8 {
	Navigate,
	No_Cors,
	Cors,
	Same_Origin,
}

// Sec-Fetch-Site's answers. None is a navigation the user started.
Site :: enum u8 {
	None,
	Same_Origin,
	Same_Site,
	Cross_Site,
}

// What a transfer does with a 3xx that carries a Location.
Redirect_Mode :: enum u8 {
	Follow, // up to MAX_REDIRECTS, on new connections
	Manual, // the 3xx is the response; the caller follows it, or not
}

Request :: struct {
	method:         string, // "" is GET
	url:            string,
	// A caller's header replaces the profile's of the same name, in that field's place
	// (request_fields); the others go where the profile puts a caller's.
	headers:        []Header,
	body:           []byte,
	timeout_ms:     int, // the whole transfer, redirects included; 0 is DEFAULT_TIMEOUT_MS
	max_body_bytes: int, // 0 is DEFAULT_MAX_BODY_BYTES
	// The session the request belongs to (pkg/session): the cookies it sends and stores,
	// the proxy every hop goes through, the TLS sessions it resumes and the client it
	// says it is. nil for none of them: no cookies, a direct connection, a full handshake,
	// the default profile. Borrowed: it must outlive on_done. Every hop of the transfer,
	// redirects included, stores the Set-Cookie it answers with before following it, and
	// sends the Cookie header the jar then holds for its URL — unless `headers` carries a
	// Cookie of its own, which wins on every hop that keeps it.
	session:        ^net_session.Session,
	// The caller sends and stores the session's cookies itself.
	own_cookies:    bool,
	// A proxy for this request alone, instead of the session's; the zero value for the
	// session's. Copied by fetch. The request then neither resumes the session's TLS
	// sessions nor adds to them: a site that issued one to the session's exit address
	// would see it come back from another, and link the two.
	proxy_override: proxy.Proxy,
	// What the request fetches, and in which mode: they pick the profile's header set and
	// the Sec-Fetch-* values. The zero values are a navigation.
	destination:    Destination,
	mode:           Mode,
	// The URL of the document making the request, which Sec-Fetch-Site, Referer and
	// Origin are computed against on every hop; "" for a navigation the user started.
	// Must be an http(s) URL parse_url takes when set; anything else is treated as "".
	initiator:      string,
	redirect:       Redirect_Mode,
}

// Handle names a transfer fetch started, for cancel. It is valid until on_done runs.
Handle :: distinct rawptr

Error :: enum {
	None,
	Invalid_URL,
	Invalid_Request, // a method or header that would break the request framing
	Unsupported_Scheme,
	DNS,
	Connect,
	TLS,
	Write,
	Read, // the connection closed before a response, or before the body was complete
	Malformed_Response,
	Head_Too_Large,
	Body_Too_Large, // as received, or as decoded from its Content-Encoding
	Decoding, // the body does not decode per its Content-Encoding (Chrome's ERR_CONTENT_DECODING_FAILED)
	Too_Many_Redirects,
	Timeout,
	No_Transport, // no transport on this target
	// The loop was destroyed before the response was complete, or the caller cancelled
	// it (cancel); also what fetch returns when called on a loop being destroyed.
	// Deviates: no Chrome counterpart (a torn-down engine shows no response at all), so
	// this is the client's own report. Pinned by destroying_the_loop_cancels_a_fetch_in_flight.
	Cancelled,
	// The proxy failed: it could not be resolved or reached, refused the CONNECT tunnel
	// (any non-2xx), or answered an absolute-form request with 407.
	Proxy,
	// An HTTP/2 failure: the server reset the stream (RST_STREAM) or refused it, ended the
	// connection with an error GOAWAY, or broke the protocol (a malformed frame or
	// response, which nghttp2 answers with a reset or GOAWAY of its own). Chrome reports
	// these as its ERR_HTTP2_* errors.
	HTTP2,
}

// Response owns every string and buffer in it, in the allocator the request ran with.
// status, headers and body describe the final response and are empty unless
// error == .None.
Response :: struct {
	error:     Error,
	status:    int,
	reason:    string,
	headers:   [dynamic]Header,
	body:      [dynamic]byte,
	url:       string, // after redirects
	redirects: int,
	allocator: runtime.Allocator,
}

// Done_Proc runs once per fetch, on the loop thread, never from inside fetch itself.
// The response is the callee's: release it with response_destroy. When the loop is
// destroyed with the fetch in flight, it runs from inside eventloop.destroy (close_begin)
// with .Cancelled; the loop is gone by then, so it must not call into it.
Done_Proc :: #type proc(response: Response, user_data: rawptr)

// fetch starts `req` on `loop` and returns at once; `on_done` reports the outcome.
// Everything in `req` is copied, so it need not outlive the call.
//
// Params:
//   allocator  Owns the Response and everything the transfer holds. A body with a
//              Content-Encoding is decoded on the loop's worker pool, through this
//              allocator, so it must be safe to use from another thread (the heap, a
//              mem.Tracking_Allocator; not context.temp_allocator or an unguarded
//              arena). It must outlive eventloop.destroy, not only the loop's run:
//              a decode the timeout overtook frees through it when it returns, after
//              on_done, and a decode a worker was running when the loop closed is freed
//              by that worker once the decode returns — within close_finish for a
//              loop's private pool, any time later for a shared one.
//
// Returns:
//   .None once `on_done` is guaranteed to run; any other error means the request did
//   not start and `on_done` will not run: .Cancelled when `loop` is being destroyed (a
//   fetch from an on_done that destroy runs).
//   handle     Set to the transfer's Handle when fetch returns .None, for cancel.
fetch :: proc(
	loop: ^eventloop.Loop,
	req: Request,
	on_done: Done_Proc,
	user_data: rawptr = nil,
	allocator := context.allocator,
	handle: ^Handle = nil,
) -> Error {
	assert(loop != nil && on_done != nil)

	if !request_is_valid(req) {
		return .Invalid_Request
	}

	url, err := parse_url(req.url, allocator)

	if err != .None {
		return err
	}

	return transfer_start(loop, req, url, on_done, user_data, allocator, handle)
}

// cancel ends the transfer `h` names: on_done runs from inside cancel with .Cancelled,
// the connection is closed and a pool job it waits on is detached. `h` must be one
// fetch returned whose on_done has not run yet; it is invalid once cancel returns.
cancel :: proc(h: Handle) {
	transfer_cancel(h)
}

// set_cookie_for_url stores one set-cookie-string in `jar` as if `url`'s response had
// sent it in a Set-Cookie header: the HTTP stack's access (HttpOnly allowed), same-site
// with its own URL. What a caller seeds a session with before the first navigation.
//
// Returns:
//   The jar's verdict, or the URL's parse error (the jar is then untouched).
set_cookie_for_url :: proc(
	jar: ^cookie.Jar,
	url: string,
	line: string,
	now_ns: i64,
) -> (
	status: cookie.Status,
	err: Error,
) {
	u := parse_url(url, context.temp_allocator) or_return
	return cookie.set_cookie(jar, cookie_source(u), line, .Http, .Same_Site, now_ns), .None
}

// cookie_source is the jar's view of a URL: its host, its path without the query, and
// whether it is a secure context.
@(private)
cookie_source :: proc(u: Url) -> cookie.Source {
	return {
		secure = cookie.is_potentially_trustworthy(u.https, u.host),
		host = u.host,
		path = strings.truncate_to_byte(u.target, '?'),
	}
}

// header returns the first header named `name`. Header names compare ASCII
// case-insensitively; core:strings.equal_fold folds Unicode too, so a server's
// `Tranſfer-Encoding` would pass for Transfer-Encoding.
header :: proc(r: ^Response, name: string) -> (value: string, ok: bool) {
	return find_header(r.headers[:], name)
}

// is_html says whether the response declares an HTML body, or declares no type at all.
is_html :: proc(r: ^Response) -> bool {
	content_type, ok := header(r, "Content-Type")

	if !ok {
		return true
	}

	media := trim_ows(strings.truncate_to_byte(content_type, ';'))
	return ascii_equal_fold(media, "text/html") || ascii_equal_fold(media, "application/xhtml+xml")
}

// charset returns the `charset` parameter of the response's Content-Type, unquoted:
// the transport-layer encoding label the HTML sniffing algorithm (pkg/html
// decode_document) ranks below a BOM and above <meta>. "" when there is none. A view
// into the header; label validity is the decoder's call, not this one's.
//
// Simpler than the Fetch standard's "extract a MIME type": the last Content-Type header
// is not preferred over an earlier one and a quoted value keeps its backslash escapes.
// Neither shape appears in tests/dom's corpus; a real labeled page carries one header
// and a bare token.
charset :: proc(r: ^Response) -> string {
	content_type, ok := header(r, "Content-Type")

	if !ok {
		return ""
	}

	rest := content_type
	for {
		semi := strings.index_byte(rest, ';')

		if semi < 0 {
			return ""
		}

		rest = rest[semi + 1:]
		param := trim_ows(strings.truncate_to_byte(rest, ';'))
		eq := strings.index_byte(param, '=')

		if eq < 0 || !ascii_equal_fold(trim_ows(param[:eq]), "charset") {
			continue
		}

		value := trim_ows(param[eq + 1:])

		if len(value) >= 2 && value[0] == '"' && value[len(value) - 1] == '"' {
			value = value[1:len(value) - 1]
		}

		return value
	}
}

response_destroy :: proc(r: ^Response) {
	context.allocator = r.allocator
	for &h in r.headers {
		delete(h.name)
		delete(h.value)
	}

	delete(r.headers)
	delete(r.body)
	delete(r.reason)
	delete(r.url)
	r^ = {}
}

@(private)
ascii_equal_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}

	for i in 0 ..< len(a) {
		if ascii_lower(a[i]) != ascii_lower(b[i]) {
			return false
		}
	}

	return true
}

@(private)
ascii_lower :: proc(b: byte) -> byte {
	return b + ('a' - 'A') if 'A' <= b && b <= 'Z' else b
}

// trim_ows drops RFC 9110 optional whitespace, space and tab, from both ends. Bytewise:
// strings.trim decodes UTF-8 and would drop every Unicode space.
@(private)
trim_ows :: proc(s: string) -> string {
	lo, hi := 0, len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t') {
		lo += 1
	}

	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t') {
		hi -= 1
	}

	return s[lo:hi]
}

@(private)
index_byte_set :: proc(s: string, set: Ascii_Set) -> int {
	for b, i in transmute([]byte)s {
		if b in set {
			return i
		}
	}

	return -1
}

@(private)
find_header :: proc(headers: []Header, name: string) -> (value: string, ok: bool) {
	for &h in headers {
		if ascii_equal_fold(h.name, name) {
			return h.value, true
		}
	}

	return "", false
}
