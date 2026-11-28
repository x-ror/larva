package larva_http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import profile "lava:pkg/profile"

// Chrome 158's request headers (#8), recorded by scripts/record-request-headers.mjs: for
// each request a page makes, the fields Chrome sent, in order, over HTTP/2 and over
// HTTP/1.1. The test builds the same requests the way Larva does — the navigation as
// `lava fetch`/`lava serve` make it, the script as page_script.odin, every fetch() and
// the XHR as pkg/runtime/fetch.odin does from what fetch.js hands it — and compares them
// field by field.
@(private = "file")
CHROME_158_H2 := #load("../../tests/headers/chrome-158-linux.h2.json", string)
@(private = "file")
CHROME_158_H1 := #load("../../tests/headers/chrome-158-linux.h1.json", string)

@(private = "file")
Recording :: struct {
	chrome:   string,
	protocol: string,
	requests: map[string][][]string,
}

// One recorded request, as Larva would issue it. `host` is the URL's host (the page is
// at a.larva.test); `caller` is what the caller hands pkg/http — fetch.js's serialized
// Headers, lowercased and sorted, with the page's cookie appended — and `jar_cookie` what
// a cookie jar adds (the script's request, which takes the page's jar).
@(private = "file")
Header_Case :: struct {
	name:        string,
	method:      string,
	host:        string,
	path:        string,
	destination: profile.Destination,
	mode:        Mode,
	initiated:   bool,
	// The initiating document's URL when it is not PAGE (the navigation chain), and
	// whether its navigation had user activation (Request.user_activation).
	initiator:   string,
	user:        bool,
	caller:      []Header,
	body:        string,
	jar_cookie:  string,
}

@(private = "file")
PAGE :: "https://a.larva.test:8443/"

@(private = "file")
CASES := [?]Header_Case {
	{name = "navigation", host = "a.larva.test", path = "/", destination = .Document, mode = .Navigate},
	{
		name = "script",
		host = "a.larva.test",
		path = "/script.js",
		destination = .Script,
		mode = .No_Cors,
		initiated = true,
		jar_cookie = "k=v",
	},
	{
		name = "fetch-same-origin",
		host = "a.larva.test",
		path = "/fetch-same-origin",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
		caller = {{"cookie", "k=v"}},
	},
	{
		name = "fetch-same-site",
		host = "b.larva.test",
		path = "/fetch-same-site",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
	},
	{
		name = "fetch-cross-site",
		host = "c.other.test",
		path = "/fetch-cross-site",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
	},
	{
		name = "fetch-no-cors",
		host = "c.other.test",
		path = "/fetch-no-cors",
		destination = .Empty,
		mode = .No_Cors,
		initiated = true,
	},
	{
		name = "fetch-mode-same-origin",
		host = "a.larva.test",
		path = "/fetch-mode-same-origin",
		destination = .Empty,
		mode = .Same_Origin,
		initiated = true,
		caller = {{"cookie", "k=v"}},
	},
	{
		name = "fetch-post",
		method = "POST",
		host = "a.larva.test",
		path = "/fetch-post",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
		caller = {{"content-type", "application/x-www-form-urlencoded"}, {"cookie", "k=v"}},
		body = "x=1",
	},
	{
		name = "fetch-user-headers",
		host = "a.larva.test",
		path = "/fetch-user-headers",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
		caller = {{"accept", "application/json"}, {"x-custom", "v"}, {"cookie", "k=v"}},
	},
	{
		name = "fetch-omit",
		host = "a.larva.test",
		path = "/fetch-omit",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
	},
	{
		name = "xhr",
		host = "a.larva.test",
		path = "/xhr",
		destination = .Empty,
		mode = .Cors,
		initiated = true,
		caller = {{"cookie", "k=v"}},
	},
	// The navigations a document starts (#13), as lava serve follows them: the jar's
	// cookie, the initiator its document's URL, a form POST with the Content-Type and
	// Cache-Control serve's navigation hop adds.
	{
		name = "nav-location",
		host = "a.larva.test",
		path = "/nav-location",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		jar_cookie = "k=v",
	},
	{
		name = "nav-form-post",
		method = "POST",
		host = "a.larva.test",
		path = "/nav-form-post",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		initiator = "https://a.larva.test:8443/nav-location",
		caller = {{"Cache-Control", "max-age=0"}, {"Content-Type", "application/x-www-form-urlencoded"}},
		body = "q=a+b",
		jar_cookie = "k=v",
	},
	{
		name = "nav-form-get",
		host = "a.larva.test",
		path = "/nav-form-get?q=a+b",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		initiator = "https://a.larva.test:8443/nav-form-post",
		jar_cookie = "k=v",
	},
	{
		name = "nav-cross-site",
		host = "c.other.test",
		path = "/nav-cross-site",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		initiator = "https://a.larva.test:8443/nav-form-get?q=a+b",
	},
	{
		name = "nav-click-page",
		host = "a.larva.test",
		path = "/nav-click-page",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		initiator = "https://c.other.test:8443/nav-cross-site",
		jar_cookie = "k=v",
	},
	{
		name = "nav-click",
		host = "a.larva.test",
		path = "/nav-click",
		destination = .Document,
		mode = .Navigate,
		initiated = true,
		initiator = "https://a.larva.test:8443/nav-click-page",
		user = true,
		jar_cookie = "k=v",
	},
}

// Every recorded request's fields, names and order and values, over HTTP/2 (pseudo-fields
// included) and over HTTP/1.1, against what Larva sends for the same request. Two values
// differ by design and are compared by shape: User-Agent and Sec-CH-UA were recorded from
// headless Chrome, whose UA says HeadlessChrome and whose brand list has no Google Chrome;
// the profile is headful Chrome's.
@(test)
request_headers_match_chrome_158 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for protocol in ([]string{"h2", "h1"}) {
		rec: Recording
		text := CHROME_158_H2 if protocol == "h2" else CHROME_158_H1
		err := json.unmarshal_string(text, &rec, allocator = context.temp_allocator)

		if !testing.expectf(t, err == nil, "%s: %v", protocol, err) {
			return
		}

		testing.expect(t, strings.contains(rec.chrome, " 158."), rec.chrome)
		n := len(rec.requests)
		testing.expectf(t, n == len(CASES), "%s: %d recorded, %d cases", protocol, n, len(CASES))

		for &c in CASES {
			want, ok := rec.requests[c.name]

			if !testing.expectf(t, ok, "%s %s: not recorded", protocol, c.name) {
				continue
			}

			got := larva_fields(&c, protocol == "h2")
			compare_fields(t, protocol, &c, got, want)
		}
	}
}

// larva_fields is what Larva sends for case `c`: h2_submit's field list (pseudo-fields
// in the profile's order, then request_fields), or build_request's head split into
// fields. The port is masked as the recording masks it.
@(private = "file")
larva_fields :: proc(c: ^Header_Case, h2: bool) -> [][2]string {
	url_text := fmt.tprintf("https://%s:8443%s", c.host, c.path)
	url, _ := parse_url(url_text, context.temp_allocator)
	initiator := c.initiator if c.initiator != "" else PAGE
	init, _ := parse_url(initiator, context.temp_allocator)
	method := c.method if c.method != "" else "GET"
	rc := hop_context(
		{
			destination = c.destination,
			mode = c.mode,
			method = method,
			initiator = initiator if c.initiated else "",
			init_url = init,
			has_init = c.initiated,
			user = c.user,
		},
		url,
	)
	body := transmute([]byte)c.body
	out := make([dynamic][2]string, context.temp_allocator)

	if h2 {
		authority := fmt.tprintf("%s:8443", c.host)
		for pseudo in profile.default_profile().h2.pseudo_order {
			switch pseudo {
			case .Method:
				append(&out, [2]string{":method", method})
			case .Authority:
				append(&out, [2]string{":authority", authority})
			case .Scheme:
				append(&out, [2]string{":scheme", "https"})
			case .Path:
				append(&out, [2]string{":path", c.path})
			}
		}

		fields := make([dynamic]Header, context.temp_allocator)
		request_fields(&fields, method, url, c.caller, body, c.jar_cookie, &rc, true)
		for &f in fields {
			append(&out, [2]string{strings.to_lower(f.name, context.temp_allocator), f.value})
		}
	} else {
		head := make([dynamic]byte, context.temp_allocator)
		build_request(&head, method, url, c.caller, body, c.jar_cookie, rc = rc)
		text := strings.truncate_to_byte(string(head[:]), 0)
		text, _, _ = strings.partition(text, "\r\n\r\n")
		_, _, text = strings.partition(text, "\r\n") // the request line
		for line in strings.split_lines_iterator(&text) {
			name, _, value := strings.partition(strings.trim_right(line, "\r"), ": ")
			append(&out, [2]string{name, value})
		}
	}

	for &f in out {
		f[1], _ = strings.replace_all(f[1], ":8443", ":PORT", context.temp_allocator)
	}

	return out[:]
}

@(private = "file")
compare_fields :: proc(t: ^testing.T, protocol: string, c: ^Header_Case, got: [][2]string, want: [][]string) {
	n := max(len(got), len(want))
	for i in 0 ..< n {
		g := got[i] if i < len(got) else [2]string{"<none>", ""}
		w := [2]string{"<none>", ""}

		if i < len(want) && len(want[i]) == 2 {
			w = {want[i][0], want[i][1]}
		}

		// A caller's field goes out under the caller's spelling, which a page's Headers
		// lowercases (request_fields' Deviates); Chrome keeps the page's.
		name_ok := g[0] == w[0] || (is_caller_field(c, g[0]) && ascii_equal_fold(g[0], w[0]))
		value_ok := g[1] == w[1]

		switch {
		case ascii_equal_fold(w[0], "user-agent"):
			chrome, _ := strings.replace(w[1], "HeadlessChrome/", "Chrome/", 1, context.temp_allocator)
			value_ok = g[1] == chrome && g[1] == profile.default_profile().user_agent
		case w[0] == "sec-ch-ua":
			value_ok = same_brands(g[1], w[1])
		}

		testing.expectf(
			t,
			name_ok && value_ok,
			"%s %s field %d: want %s: %s, got %s: %s",
			protocol,
			c.name,
			i,
			w[0],
			w[1],
			g[0],
			g[1],
		)
	}
}

@(private = "file")
is_caller_field :: proc(c: ^Header_Case, name: string) -> bool {
	for &h in c.caller {
		if h.name == name {
			return true
		}
	}

	return false
}

// same_brands says whether Larva's Sec-CH-UA lists the profile's brands, every brand of
// headless Chrome's among them (all but HeadlessChrome itself, which headful Chrome
// replaces with Google Chrome), in the recorded `"brand";v="major"` form.
@(private = "file")
same_brands :: proc(larva, chrome: string) -> bool {
	items := strings.split(larva, ", ", context.temp_allocator)

	if len(items) != len(profile.default_profile().ua_data.brands) {
		return false
	}

	for b in profile.default_profile().ua_data.brands {
		if !strings.contains(larva, fmt.tprintf("\"%s\";v=\"%s\"", b.brand, b.version)) {
			return false
		}
	}

	rest := chrome
	for item in strings.split_iterator(&rest, ", ") {
		if !strings.contains(item, "HeadlessChrome") && !strings.contains(larva, item) {
			return false
		}
	}

	return true
}
