package larva_http

import "core:strings"

// RFC 9110 `tchar`: what a method token may contain.
@(private = "file")
TOKEN_PUNCTUATION :: Ascii_Set{'!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~'}

// Dropped when a redirect leaves the origin, as Fetch and Node's undici do: they would
// hand the next host credentials meant for this one.
@(private = "file")
CREDENTIAL_HEADERS :: [?]string{"Authorization", "Cookie", "Proxy-Authorization", "Host"}
// The Fetch standard's "request-body-header names": dropped when a redirect turns the
// request into a GET without a body, or the request would promise a body it never sends.
@(private = "file")
BODY_HEADERS :: [?]string{"Content-Length", "Content-Type", "Content-Encoding", "Content-Language", "Content-Location"}

// Request line, Host and the defaults below, so build_request grows its buffer once.
@(private = "file")
DEFAULT_HEAD_BYTES :: 256

@(private = "file", rodata)
DEFAULT_HEADERS := [?]Header {
	{"User-Agent", DEFAULT_USER_AGENT},
	{"Accept", "*/*"},
	{"Connection", "close"},
}

// request_is_valid accepts what HTTP/1.1 can carry as given: a method and header names
// made of token characters (RFC 9110 §5.1), header values without control characters
// other than tab (§5.5). Transfer-Encoding is refused: the body is always sent whole,
// with a Content-Length, and the two must not be sent together (RFC 9112 §6.1).
@(private)
request_is_valid :: proc(req: Request) -> bool {
	if req.method != "" && !is_token(req.method) {
		return false
	}

	for &h in req.headers {
		if !is_token(h.name) || ascii_equal_fold(h.name, "Transfer-Encoding") {
			return false
		}

		for b in transmute([]byte)h.value {
			if (b < ' ' && b != '\t') || b == 0x7F {
				return false
			}
		}
	}

	return true
}

// build_request writes the request head and body into `out`, grown once up front. A
// caller's header replaces the default of the same name; `cookie`, the jar's Cookie
// value for this URL ("" for none), is sent only when the caller sent no Cookie.
// `absolute` writes the target in absolute-form, for an http proxy, which then also
// gets `proxy_authorization` ("" for none).
@(private)
build_request :: proc(
	out: ^[dynamic]byte,
	method: string,
	url: Url,
	headers: []Header,
	body: []byte,
	cookie := "",
	absolute := false,
	proxy_authorization := "",
) {
	clear(out)
	sb := strings.Builder {
		buf = out^,
	}

	size :=
		len(method) +
		2 * len(url.host) +
		len(url.target) +
		len(body) +
		len(cookie) +
		len(proxy_authorization) +
		DEFAULT_HEAD_BYTES
	for &h in headers {
		size += len(h.name) + len(": \r\n") + len(h.value)
	}

	strings.builder_grow(&sb, size)
	strings.write_string(&sb, method)
	strings.write_byte(&sb, ' ')

	if absolute {
		strings.write_string(&sb, "https://" if url.https else "http://")
		write_host_header(&sb, url)
	}

	strings.write_string(&sb, url.target)
	strings.write_string(&sb, " HTTP/1.1\r\n")

	if !has_header(headers, "Host") {
		strings.write_string(&sb, "Host: ")
		write_host_header(&sb, url)
		strings.write_string(&sb, "\r\n")
	}

	for &d in DEFAULT_HEADERS {
		if !has_header(headers, d.name) {
			write_header(&sb, d)
		}
	}

	// Not among the defaults: what is offered depends on the URL.
	if !has_header(headers, "Accept-Encoding") {
		write_header(&sb, {"Accept-Encoding", accept_encoding(url)})
	}

	if cookie != "" && !has_header(headers, "Cookie") {
		write_header(&sb, {"Cookie", cookie})
	}

	if absolute && proxy_authorization != "" && !has_header(headers, "Proxy-Authorization") {
		write_header(&sb, {"Proxy-Authorization", proxy_authorization})
	}

	if (len(body) > 0 || method_has_body(method)) && !has_header(headers, "Content-Length") {
		strings.write_string(&sb, "Content-Length: ")
		strings.write_int(&sb, len(body))
		strings.write_string(&sb, "\r\n")
	}

	for &h in headers {
		write_header(&sb, h)
	}

	strings.write_string(&sb, "\r\n")
	strings.write_bytes(&sb, body)
	out^ = sb.buf
}

// h2_request_headers appends the regular fields of an HTTP/2 request to `fields`,
// after its pseudo-fields: build_request's defaults and rules in build_request's order,
// less what HTTP/2 does not carry. Host becomes :authority (h2_submit); Connection and
// the other connection-specific fields RFC 9113 §8.2.2 forbids are dropped, the default
// `Connection: close` and a caller's alike, as Chrome drops them. Views, not copies:
// `fields` must not outlive the arguments.
@(private)
h2_request_headers :: proc(
	fields: ^[dynamic]Header,
	method: string,
	url: Url,
	headers: []Header,
	body: []byte,
	cookie: string,
) {
	for &d in DEFAULT_HEADERS {
		if !has_header(headers, d.name) && !is_connection_specific(d.name) {
			append(fields, d)
		}
	}

	if !has_header(headers, "Accept-Encoding") {
		append(fields, Header{"Accept-Encoding", accept_encoding(url)})
	}

	if cookie != "" && !has_header(headers, "Cookie") {
		append(fields, Header{"Cookie", cookie})
	}

	if (len(body) > 0 || method_has_body(method)) && !has_header(headers, "Content-Length") {
		append(fields, Header{"Content-Length", length_text(len(body))})
	}

	for &h in headers {
		if !is_connection_specific(h.name) && !ascii_equal_fold(h.name, "Host") {
			append(fields, h)
		}
	}
}

// drop_headers removes every header named in `names`, freeing its strings and keeping
// the list's allocation, so it is freed with the size it was made with.
@(private)
drop_headers :: proc(headers: ^[dynamic]Header, names: []string) {
	allocator := headers.allocator
	n := 0
	for &h in headers {
		drop := false
		for name in names {
			if ascii_equal_fold(h.name, name) {
				drop = true
				break
			}
		}

		if drop {
			delete(h.name, allocator)
			delete(h.value, allocator)
			continue
		}

		headers[n] = h
		n += 1
	}

	resize(headers, n)
}

@(private)
credential_headers :: proc() -> []string {
	@(static) names := CREDENTIAL_HEADERS
	return names[:]
}

@(private)
body_headers :: proc() -> []string {
	@(static) names := BODY_HEADERS
	return names[:]
}

@(private = "file")
write_header :: proc(sb: ^strings.Builder, h: Header) {
	strings.write_string(sb, h.name)
	strings.write_string(sb, ": ")
	strings.write_string(sb, h.value)
	strings.write_string(sb, "\r\n")
}

@(private = "file")
has_header :: proc(headers: []Header, name: string) -> bool {
	for &h in headers {
		if ascii_equal_fold(h.name, name) {
			return true
		}
	}

	return false
}

// RFC 9113 §8.2.2's connection-specific fields, which an HTTP/2 request must not carry.
// TE is among them unless it is `trailers`, which this client never sends.
@(private = "file")
is_connection_specific :: proc(name: string) -> bool {
	for n in ([]string{"Connection", "Keep-Alive", "Proxy-Connection", "Transfer-Encoding", "Upgrade", "TE"}) {
		if ascii_equal_fold(name, n) {
			return true
		}
	}

	return false
}

// length_text formats a Content-Length in the temp allocator.
@(private = "file")
length_text :: proc(n: int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_int(&sb, n)
	return strings.to_string(sb)
}

@(private = "file")
method_has_body :: proc(method: string) -> bool {
	return method == "POST" || method == "PUT" || method == "PATCH"
}

@(private = "file")
is_token_char :: proc(b: byte) -> bool {
	return ('A' <= b && b <= 'Z') || ('a' <= b && b <= 'z') || ('0' <= b && b <= '9') || b in TOKEN_PUNCTUATION
}

@(private = "file")
is_token :: proc(s: string) -> bool {
	if s == "" {
		return false
	}

	for b in transmute([]byte)s {
		if !is_token_char(b) {
			return false
		}
	}

	return true
}
