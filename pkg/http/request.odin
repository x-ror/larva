package larva_http

import "core:strings"
import cookie_pkg "lava:pkg/http/cookie"
import profile "lava:pkg/profile"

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

// Request line, Host, Connection and the profile's fields, so build_request grows its
// buffer once.
@(private = "file")
DEFAULT_HEAD_BYTES :: 1024

// What each Header_Field slot is named on the wire, in Chrome's HTTP/1.1 spelling
// (tests/headers/chrome-158-linux.h1.json: its own fields capitalized, the client hints
// and Priority lowercase); HTTP/2 lowercases every name (h2_submit). Caller has no name.
@(private = "file", rodata)
FIELD_NAMES := [profile.Header_Field]string {
	.Content_Length            = "Content-Length",
	.Caller                    = "",
	.Sec_CH_UA                 = "sec-ch-ua",
	.Sec_CH_UA_Mobile          = "sec-ch-ua-mobile",
	.Sec_CH_UA_Platform        = "sec-ch-ua-platform",
	.Upgrade_Insecure_Requests = "Upgrade-Insecure-Requests",
	.User_Agent                = "User-Agent",
	.Caller_Accept             = "Accept",
	.Caller_Content_Type       = "Content-Type",
	.Accept                    = "Accept",
	.Origin                    = "Origin",
	.Sec_Fetch_Site            = "Sec-Fetch-Site",
	.Sec_Fetch_Mode            = "Sec-Fetch-Mode",
	.Sec_Fetch_User            = "Sec-Fetch-User",
	.Sec_Fetch_Dest            = "Sec-Fetch-Dest",
	.Referer                   = "Referer",
	.Accept_Encoding           = "Accept-Encoding",
	.Accept_Language           = "Accept-Language",
	.Cookie                    = "Cookie",
	.Priority                  = "priority",
}

@(private = "file", rodata)
MODE_NAMES := [Mode]string {
	.Navigate    = "navigate",
	.No_Cors     = "no-cors",
	.Cors        = "cors",
	.Same_Origin = "same-origin",
}

@(private = "file", rodata)
DEST_NAMES := [profile.Destination]string {
	.Document = "document",
	.Script   = "script",
	.Empty    = "empty",
}

@(private = "file", rodata)
SITE_NAMES := [Site]string {
	.None        = "none",
	.Same_Origin = "same-origin",
	.Same_Site   = "same-site",
	.Cross_Site  = "cross-site",
}

// Request_Context is what one hop of a request says about where it comes from, beyond
// its URL: the inputs of its destination's header set. The zero value is a navigation
// the user started (Sec-Fetch-Site none, Sec-Fetch-User ?1, no Referer or Origin), what
// `lava fetch` and `lava serve` make. Strings are views the transfer owns.
@(private)
Request_Context :: struct {
	destination: profile.Destination,
	mode:        Mode,
	// The hop's Sec-Fetch-Site: the initiator against this URL and every URL before it
	// in the redirect chain (the Fetch Metadata spec takes the worst of them).
	site:        Site,
	// A document made the request; false for a navigation the user started.
	initiated:   bool,
	// The document's navigation had user activation (Request.user_activation).
	user:        bool,
	// "" sends none.
	referer:     string,
	origin:      string,
}

// Hop_Inputs is what hop_context needs of a transfer besides the hop's URL.
@(private)
Hop_Inputs :: struct {
	destination: profile.Destination,
	mode:        Mode,
	method:      string,
	// The initiator (Request.initiator) and its parse; has_init false for a navigation
	// the user started.
	initiator:   string,
	init_url:    Url,
	has_init:    bool,
	// The worst Sec-Fetch-Site of the hops before this one.
	site_floor:  Site,
	// The Fetch standard's tainted origin flag: a redirect went from one origin to
	// another while the request was already cross-origin, so Origin is sent as "null".
	tainted:     bool,
	user:        bool,
}

// hop_context answers Request_Context for one hop of a request to `url`: Sec-Fetch-Site
// against the initiator, no better than any hop before it; the Referer the initiator's
// URL gives; and Origin, which a request from a document carries when it is a CORS one
// to another origin or has a method other than GET and HEAD (the Fetch standard's
// "append a request Origin header"), as "null" once its origin is tainted. Strings in the
// temp arena or views into `hop`.
//
// Node:
//   Chrome 158, tests/headers/chrome-158-linux.*.json: Origin on the same-site and
//   cross-site cors fetches and the same-origin POST, none on the same-origin GET or the
//   no-cors one; pinned by request_headers_match_chrome_158.
@(private)
hop_context :: proc(hop: Hop_Inputs, url: Url) -> (rc: Request_Context) {
	rc.destination, rc.mode = hop.destination, hop.mode

	if !hop.has_init {
		return
	}

	rc.initiated = true
	rc.user = hop.user
	rc.site = max(hop.site_floor, request_site(hop.init_url, url))
	rc.referer = request_referer(hop.initiator, hop.init_url, url)
	cross := !same_origin(hop.init_url, url)

	if (hop.mode == .Cors && cross) || (hop.method != "GET" && hop.method != "HEAD") {
		if hop.tainted {
			rc.origin = "null"
		} else {
			sb := strings.builder_make(context.temp_allocator)
			write_origin(&sb, hop.init_url)
			rc.origin = strings.to_string(sb)
		}
	}

	return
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

// build_request writes the request head and body into `out`, grown once up front: the
// request line, Host and `Connection: keep-alive` (how Chrome opens every HTTP/1.1
// request, tests/headers/chrome-158-linux.h1.json), then request_fields. `cookie`, the
// jar's Cookie value for this URL ("" for none), is sent only when the caller sent no
// Cookie. `absolute` writes the target in absolute-form, for an http proxy, which then
// also gets `proxy_authorization` ("" for none).
//
// The connection still carries one exchange (transfer_linux.odin): keep-alive is what
// Chrome says, and closing after the response is the client's right whatever it said.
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
	rc: Request_Context = {},
) {
	rc := rc
	clear(out)
	sb := strings.Builder {
		buf = out^,
	}

	fields := make([dynamic]Header, 0, 24 + len(headers), context.temp_allocator)
	request_fields(&fields, method, url, headers, body, cookie, &rc, false)
	size :=
		len(method) + 2 * len(url.host) + len(url.target) + len(body) + len(proxy_authorization) + DEFAULT_HEAD_BYTES
	for &h in fields {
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

	if i := header_index(headers, "Host"); i >= 0 {
		write_header(&sb, headers[i])
	} else {
		strings.write_string(&sb, "Host: ")
		write_host_header(&sb, url)
		strings.write_string(&sb, "\r\n")
	}

	if i := header_index(headers, "Connection"); i >= 0 {
		write_header(&sb, headers[i])
	} else {
		write_header(&sb, {"Connection", "keep-alive"})
	}

	for &h in fields {
		write_header(&sb, h)
	}

	if absolute && proxy_authorization != "" && !has_header(headers, "Proxy-Authorization") {
		write_header(&sb, {"Proxy-Authorization", proxy_authorization})
	}

	strings.write_string(&sb, "\r\n")
	strings.write_bytes(&sb, body)
	out^ = sb.buf
}

// request_fields appends the regular header fields of a request to `fields`, in the
// order the profile gives its destination (profile.Request_Headers): the client's own
// values; a caller's field in the slot of its name, under the caller's spelling of it;
// the caller's other fields at Caller. Host and Connection are not among them: HTTP/1.1
// writes them first (build_request), HTTP/2 makes Host its :authority and drops what
// RFC 9113 §8.2.2 forbids (`h2`). Only HTTP/2 carries Priority. Views into the temp
// arena, the profile or the arguments: `fields` must not outlive any of them.
//
// Node:
//   Chrome 158, tests/headers/chrome-158-linux.{h1,h2}.json, pinned field by field by
//   cmd/lava/request_headers_test.odin. Sec-Fetch-* and the client hints go only to a
//   potentially trustworthy URL (https, or http to loopback), as the Fetch Metadata and
//   Client Hints specs restrict them; Upgrade-Insecure-Requests goes everywhere.
//   Unrecorded for plain http: the recordings are https only.
// Deviates:
//   A caller's field keeps the caller's spelling, as Chrome's does; but a page's Headers
//   object lowercases every name, so a page's `X-Custom` goes out as `x-custom` on
//   HTTP/1.1 (HTTP/2 lowercases both). Pinned by the same test.
@(private)
request_fields :: proc(
	fields: ^[dynamic]Header,
	method: string,
	url: Url,
	headers: []Header,
	body: []byte,
	cookie: string,
	rc: ^Request_Context,
	h2: bool,
) {
	p := profile.default_profile()
	set := &p.headers[rc.destination]
	trustworthy := is_trustworthy(url)

	for field in set.order {
		name := FIELD_NAMES[field]

		#partial switch field {
		case .Caller:
			for &h in headers {
				skip :=
					slot_named(set.order, h.name) ||
					ascii_equal_fold(h.name, "Host") ||
					ascii_equal_fold(h.name, "Connection") ||
					(h2 && is_connection_specific(h.name))

				if !skip {
					append(fields, h)
				}
			}

			continue
		case .Caller_Accept, .Caller_Content_Type:
			if i := header_index(headers, name); i >= 0 {
				append(fields, headers[i])
			}

			continue
		}

		// The caller's value, unless a Caller_* slot of the same name took it already.
		if i := header_index(headers, name); i >= 0 {
			if !(field == .Accept && slot_in(set.order, .Caller_Accept)) {
				append(fields, headers[i])
			}

			continue
		}

		value := ""
		#partial switch field {
		case .Content_Length:
			if len(body) > 0 || method_has_body(method) {
				value = length_text(len(body))
			}
		case .Sec_CH_UA:
			value = sec_ch_ua(p) if trustworthy else ""
		case .Sec_CH_UA_Mobile:
			value = ("?1" if p.ua_data.mobile else "?0") if trustworthy else ""
		case .Sec_CH_UA_Platform:
			value = quoted(p.ua_data.platform) if trustworthy else ""
		case .Upgrade_Insecure_Requests:
			value = "1"
		case .User_Agent:
			value = p.user_agent
		case .Accept:
			value = set.accept
		case .Origin:
			value = rc.origin
		case .Sec_Fetch_Site:
			value = SITE_NAMES[rc.site] if trustworthy else ""
		case .Sec_Fetch_Mode:
			value = MODE_NAMES[rc.mode] if trustworthy else ""
		case .Sec_Fetch_User:
			// A navigation the user started, or one a document started with user
			// activation (a trusted click): the spec's "user-activated" flag. A script's
			// location.href or form.submit() has none (tests/headers/: nav-location,
			// nav-form-* without the field, nav-click with it).
			value = "?1" if trustworthy && rc.mode == .Navigate && (!rc.initiated || rc.user) else ""
		case .Sec_Fetch_Dest:
			value = DEST_NAMES[rc.destination] if trustworthy else ""
		case .Referer:
			value = rc.referer
		case .Accept_Encoding:
			value = accept_encoding(url)
		case .Accept_Language:
			value = accept_language(p)
		case .Cookie:
			value = cookie
		case .Priority:
			value = set.priority if h2 else ""
		}

		if value != "" {
			append(fields, Header{name, value})
		}
	}
}

// is_trustworthy says whether `url` is a potentially trustworthy URL (Secure Contexts
// §3.1): https, or http to a loopback host. The cookie jar draws the same line.
@(private)
is_trustworthy :: proc(url: Url) -> bool {
	return cookie_pkg.is_potentially_trustworthy(url.https, url.host)
}

// request_site is Sec-Fetch-Site for a request from `from` (the initiator's URL) to
// `to`: same-origin, then same-site (cookie.same_site's registrable-domain rule, the
// schemes alike), else cross-site.
@(private)
request_site :: proc(from, to: Url) -> Site {
	if same_origin(from, to) {
		return .Same_Origin
	}

	return .Same_Site if cookie_pkg.same_site(from.https, from.host, to.https, to.host) else .Cross_Site
}

// request_referer is the Referer of a request from `from` (whose full text is
// `from_text`) to `to` under Chrome's default policy, strict-origin-when-cross-origin:
// the URL without its fragment to its own origin, its origin elsewhere, none from https
// to http. In the temp arena, or a view into `from_text`.
@(private)
request_referer :: proc(from_text: string, from, to: Url) -> string {
	if same_origin(from, to) {
		return strings.truncate_to_byte(from_text, '#')
	}

	if from.https && !to.https {
		return ""
	}

	sb := strings.builder_make(context.temp_allocator)
	write_origin(&sb, from)
	strings.write_byte(&sb, '/')
	return strings.to_string(sb)
}

// write_origin writes the serialized origin of `u`: scheme, host, and the port when it
// is not the scheme's default.
@(private)
write_origin :: proc(sb: ^strings.Builder, u: Url) {
	strings.write_string(sb, "https://" if u.https else "http://")
	write_host_header(sb, u)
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

// sec_ch_ua is the Sec-CH-UA value of profile `p`: its brands in their GREASE order,
// each `"brand";v="major"`, as navigator.userAgentData.brands lists them. Temp arena.
@(private = "file")
sec_ch_ua :: proc(p: ^profile.Client_Profile) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for b, i in p.ua_data.brands {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}

		strings.write_byte(&sb, '"')
		strings.write_string(&sb, b.brand)
		strings.write_string(&sb, "\";v=\"")
		strings.write_string(&sb, b.version)
		strings.write_byte(&sb, '"')
	}

	return strings.to_string(sb)
}

// accept_language is the Accept-Language of profile `p`: its languages, the first one
// bare and each after it weighted 0.1 less, down to 0.1 — Chrome's
// net::HttpUtil::GenerateAcceptLanguageHeader, which yields "en-US,en;q=0.9" for the
// recorded ["en-US", "en"]. Temp arena.
@(private = "file")
accept_language :: proc(p: ^profile.Client_Profile) -> string {
	sb := strings.builder_make(context.temp_allocator)
	q := 10
	for lang, i in p.languages {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}

		strings.write_string(&sb, lang)

		if i > 0 {
			strings.write_string(&sb, ";q=0.")
			strings.write_int(&sb, q)
		}

		q = max(q - 1, 1)
	}

	return strings.to_string(sb)
}

@(private = "file")
quoted :: proc(s: string) -> string {
	return strings.concatenate({"\"", s, "\""}, context.temp_allocator)
}

// slot_named says whether a slot of `order` other than Caller is named `name`.
@(private = "file")
slot_named :: proc(order: []profile.Header_Field, name: string) -> bool {
	for f in order {
		if f != .Caller && ascii_equal_fold(FIELD_NAMES[f], name) {
			return true
		}
	}

	return false
}

@(private = "file")
slot_in :: proc(order: []profile.Header_Field, field: profile.Header_Field) -> bool {
	for f in order {
		if f == field {
			return true
		}
	}

	return false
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
	return header_index(headers, name) >= 0
}

@(private = "file")
header_index :: proc(headers: []Header, name: string) -> int {
	for &h, i in headers {
		if ascii_equal_fold(h.name, name) {
			return i
		}
	}

	return -1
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
