package larva_http

// A document's subresource requests (a `<script src>`, docs/LARVA.md stage 4): the URL a
// reference names against the document's. Here because the URL split it needs is the
// transport's own (parse_url), which a caller outside the package cannot reach. The
// request headers that depend on where a request goes relative to its document are the
// transfer's (Request.initiator, request_context).

// resolve resolves `ref` against `base`, an absolute http(s) URL, the way a Location is
// resolved (resolve_url: RFC 3986 §5.2.2, dot segments removed).
//
// Returns:
//   The URL, allocated with `allocator`; ok false, and nothing allocated, when `base` is
//   not an http(s) URL this transport takes or the result is not one (another scheme —
//   data:, blob:, javascript: — or a malformed authority).
// Deviates:
//   RFC 3986, not the WHATWG URL parser: tabs and newlines inside `ref` are not removed,
//   and a backslash is not a slash. A page's own resolution (`new URL`, internal/url)
//   is the WHATWG one; this one serves only the native subresource loader. Unrecorded.
resolve :: proc(base, ref: string, allocator := context.allocator) -> (url: string, ok: bool) {
	if _, err := parse_url(base, context.temp_allocator); err != .None {
		return "", false
	}

	out := resolve_url(base, ref, allocator)

	if _, err := parse_url(out, context.temp_allocator); err != .None {
		delete(out, allocator)
		return "", false
	}

	return out, true
}
