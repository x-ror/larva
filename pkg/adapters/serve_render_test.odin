// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere).
#+build linux
package larva_adapters

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// What a render answers: the document after load, waits, scripts, timeouts, kills and a proxy.

// The document a request names is fetched (through a redirect), its inline script runs
// against the live DOM, and the response is the serialization once `load` has fired —
// with the final URL, the origin's status and the timing as headers.
@(test)
serve_renders_the_document_after_load :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	r := render(s.server.port, origin.port, "/go/a")
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "want 200: %s", describe(r))
	testing.expectf(
		t,
		strings.contains(r.body, `<p id="x">js ran at /a</p>`),
		"the script's DOM write is missing: %s",
		r.body,
	)
	testing.expectf(t, !strings.contains(r.body, `id="late"`), "captured after the post-load timer: %s", r.body)
	testing.expectf(t, strings.has_prefix(r.body, "<!DOCTYPE html><html>"), "not a serialized document: %q", r.body)
	final := reply_header(r, HEADER_FINAL_URL)
	testing.expectf(t, final == fmt.tprintf("http://127.0.0.1:%d/a", origin.port), "final URL %q", final)
	testing.expect_value(t, reply_header(r, HEADER_STATUS), "200")
	timing := reply_header(r, HEADER_TIMING)
	testing.expectf(
		t,
		strings.contains(timing, "navigate;dur=") &&
		strings.contains(timing, "render;dur=") &&
		strings.contains(timing, "total;dur="),
		"timing header %q",
		timing,
	)
	testing.expect_value(t, reply_header(r, "Content-Type"), "text/html; charset=utf-8")

	// The origin's own status travels as metadata; the page is still rendered.
	missing := render(s.server.port, origin.port, "/nope")
	defer reply_destroy(&missing)
	testing.expectf(t, missing.status == 200, "a 404 page is still a page: %s", describe(missing))
	testing.expect_value(t, reply_header(missing, HEADER_STATUS), "404")
}

// A page's external script is fetched from its origin over the network on the worker's
// loop (pkg/runtime/page_script.odin), with the parser paused until it has run.
@(test)
serve_runs_external_scripts_from_the_origin :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	r := render(s.server.port, origin.port, "/ext")
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "want 200: %s", describe(r))
	testing.expectf(
		t,
		strings.contains(r.body, `<body data-after="external ran"><p id="x">external ran</p>`),
		"the external script did not run before the parser went on: %s",
		r.body,
	)
}

// A selector wait runs past `load`: the element the load listener's timer inserts is in
// the capture with the wait and not without it (above). One that never matches fails as
// soon as the page has nothing left to run, and an invalid one is the caller's error.
@(test)
serve_waits_for_a_selector_after_load :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	r := render(s.server.port, origin.port, "/a", "&selector=%23late")
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "want 200: %s", describe(r))
	testing.expectf(
		t,
		strings.contains(r.body, `<div id="late"></div>`),
		"the waited-for element is missing: %s",
		r.body,
	)

	none := render(s.server.port, origin.port, "/a", "&selector=%23never&timeout=20000")
	defer reply_destroy(&none)
	testing.expectf(
		t,
		none.status == 500 && reply_header(none, HEADER_ERROR) == "selector_not_found",
		"want selector_not_found: %s",
		describe(none),
	)
	testing.expectf(
		t,
		none.elapsed < 5 * time.Second,
		"an unmatchable wait took %v: it waited for the timeout",
		none.elapsed,
	)

	bad := render(s.server.port, origin.port, "/a", "&selector=%5B%5B")
	defer reply_destroy(&bad)
	testing.expectf(
		t,
		bad.status == 400 && reply_header(bad, HEADER_ERROR) == "bad_request",
		"want bad_request for an invalid selector: %s",
		describe(bad),
	)
}

// The custom script runs after the waits with _resolve/_reject/_delay in scope; with
// result=script the response is the resolved value as JSON, otherwise the document as
// the script left it. A throw, a rejection or a syntax error is script_error with the
// engine's message.
@(test)
serve_runs_the_custom_script :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	script :: proc(src: string) -> string {
		return net.percent_encode(src, context.temp_allocator)
	}

	value := render(
		port,
		origin.port,
		"/a",
		fmt.tprintf(
			"&result=script&script=%s",
			script(
				"await _delay(5); _resolve({title: document.title, x: document.getElementById('x').textContent, n: [1, 2]});",
			),
		),
	)
	defer reply_destroy(&value)
	testing.expectf(t, value.status == 200, "want 200: %s", describe(value))
	testing.expect_value(t, value.body, `{"title":"t","x":"js ran at /a","n":[1,2]}`)
	testing.expect_value(t, reply_header(value, "Content-Type"), "application/json")

	dom := render(port, origin.port, "/a", fmt.tprintf("&script=%s", script("document.title = 'set'; _resolve();")))
	defer reply_destroy(&dom)
	testing.expectf(
		t,
		dom.status == 200 && strings.contains(dom.body, "<title>set</title>"),
		"the script's write is missing: %s",
		describe(dom),
	)

	cases := [?]struct {
		src:  string,
		want: string,
	} {
		{"throw new TypeError('thrown')", "TypeError: thrown"},
		{"_reject(new Error('rejected'))", "Error: rejected"},
		{"_resolve(1n)", "not JSON-serializable"},
		{"})(", "SyntaxError"},
		// Nothing left to run and never settled: an error now, not at the timeout.
		{"new Promise(() => {})", "never settled"},
	}
	for c in cases {
		r := render(port, origin.port, "/a", fmt.tprintf("&script=%s", script(c.src)))
		defer reply_destroy(&r)
		testing.expectf(
			t,
			r.status == 500 &&
			reply_header(r, HEADER_ERROR) == "script_error" &&
			strings.contains(r.body, c.want),
			"%q: want script_error with %q: %s",
			c.src,
			c.want,
			describe(r),
		)
	}
}

// `_scrollBottom` drives an infinite feed to its end: it scrolls to the estimated
// bottom, the page's scroll listener appends a page, the document grows, and it scrolls
// again until the height stops growing.
@(test)
serve_script_scrolls_to_the_bottom :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	src :=
		"const h = await _scrollBottom(20, 5); _resolve({pages, items: document.querySelectorAll('.item').length, " +
		"bottom: scrollY + innerHeight === h, grew: h > innerHeight});"
	r := render(
		s.server.port,
		origin.port,
		"/feed",
		fmt.tprintf("&result=script&script=%s", net.percent_encode(src, context.temp_allocator)),
	)
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "want 200: %s", describe(r))
	testing.expect_value(t, r.body, `{"pages":4,"items":320,"bottom":true,"grew":true}`)
}

// The hard timeout covers the whole request: a page that never reaches `load` is
// answered kill_timeout once it passes, not later.
@(test)
serve_times_out_a_page_that_never_loads :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	r := render(s.server.port, origin.port, "/interval", "&timeout=300")
	defer reply_destroy(&r)
	testing.expectf(
		t,
		r.status == 504 && reply_header(r, HEADER_ERROR) == "kill_timeout",
		"want kill_timeout: %s",
		describe(r),
	)
	testing.expectf(t, r.elapsed >= 300 * time.Millisecond, "answered after %v, before its timeout", r.elapsed)
	testing.expectf(t, r.elapsed < 3 * time.Second, "answered after %v, long past its 300 ms timeout", r.elapsed)
}

// A network-idle wait (#13) runs past `load` until no fetch or XMLHttpRequest has been in
// flight for idle_ms: the SPA's chained requests render into the capture, which `load`
// alone misses — and its window (100 ms) is shorter than the fetch (ORIGIN_SLOW_MS), so
// only the in-flight count, not the quiet clock alone, holds it. Timers do not hold it — a setInterval page that never reaches `load`
// finishes — and a page whose network never goes quiet ends at its timeout.
@(test)
serve_waits_for_network_idle :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port

	at_load := render(port, origin.port, "/spa")
	defer reply_destroy(&at_load)
	testing.expectf(t, at_load.status == 200, "wait=load: want 200: %s", describe(at_load))
	testing.expectf(
		t,
		strings.contains(at_load.body, `<p id="out">empty</p>`) && !strings.contains(at_load.body, "more-from-xhr"),
		"wait=load captured after the SPA's requests: %s",
		at_load.body,
	)

	idle := render(port, origin.port, "/spa", "&wait=networkidle&idle_ms=100")
	defer reply_destroy(&idle)
	testing.expectf(t, idle.status == 200, "wait=networkidle: want 200: %s", describe(idle))
	testing.expectf(
		t,
		strings.contains(idle.body, `<p id="out">data-from-fetch</p>`) &&
		strings.contains(idle.body, `<div id="more">more-from-xhr</div>`),
		"wait=networkidle: the fetch and XHR renders are missing: %s",
		idle.body,
	)
	// Once the XHR's render ran the loop has nothing left that could start a request, so
	// the wait ends then rather than sitting out the window.
	testing.expectf(
		t,
		idle.elapsed >= ORIGIN_SLOW_MS * time.Millisecond && idle.elapsed < 2 * time.Second,
		"answered after %v: not after the slow fetch, or long past it",
		idle.elapsed,
	)

	interval := render(port, origin.port, "/interval", "&wait=networkidle2&idle_ms=100&timeout=5000")
	defer reply_destroy(&interval)
	testing.expectf(t, interval.status == 200, "a perpetual timer held the network-idle wait: %s", describe(interval))
	// The timer keeps the loop alive, so the quiet window is sat out in full.
	testing.expectf(
		t,
		interval.elapsed >= 100 * time.Millisecond && interval.elapsed < 3 * time.Second,
		"answered after %v: not after its 100 ms quiet window, or long past it",
		interval.elapsed,
	)

	busy := render(port, origin.port, "/poll", "&wait=networkidle&idle_ms=100&timeout=600")
	defer reply_destroy(&busy)
	testing.expectf(
		t,
		busy.status == 504 &&
		reply_header(busy, HEADER_ERROR) == "kill_timeout" &&
		strings.contains(busy.body, "network did not go idle"),
		"want kill_timeout for a network that never idles: %s",
		describe(busy),
	)
}

// A `<script src>` fetched over the network counts toward a network-idle wait (#13) as a
// fetch does: one inserted at `load`, behind a timer that keeps the loop alive, is still
// in flight when the quiet window (50 ms, shorter than ORIGIN_SLOW_MS) would close, and
// the wait sits it out. An async script still being fetched at DOMContentLoaded delays
// `load` itself, as in Chrome, so it runs while the document is `interactive`.
@(test)
serve_network_idle_waits_for_script_fetches :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port

	late := render(port, origin.port, "/late-script", "&wait=networkidle&idle_ms=50")
	defer reply_destroy(&late)
	testing.expectf(
		t,
		late.status == 200 && strings.contains(late.body, `<p id="out">script ran complete</p>`),
		"wait=networkidle captured before the script inserted at load ran: %s",
		describe(late),
	)

	early := render(port, origin.port, "/async-script", "&wait=networkidle&idle_ms=50")
	defer reply_destroy(&early)
	testing.expectf(
		t,
		early.status == 200 && strings.contains(early.body, `<p id="out">script ran interactive</p>`),
		"wait=networkidle: the async script did not delay load: %s",
		describe(early),
	)
}

// A page that spins in one entry is killed by its CPU budget and reported page_killed;
// the worker it ran on goes on to serve the next request.
@(test)
serve_reports_a_page_killed_by_its_cpu_budget :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1, pages_per_thread = 1, cpu_budget_ms = 200})

	if !started {
		return
	}

	defer serve_stop(s)

	// Bounds the budget from above with a script that ends by itself: 10 s of it against
	// 200 ms of CPU must be killed, and a 200 means the budget was not enforced; no assertion
	// reads a clock. First, because /spin below never ends on its own: under a budget in the
	// wrong unit it would hold the test (and serve_stop) until that budget ran out.
	finite := render(
		s.server.port,
		origin.port,
		"/a",
		"&timeout=30000&script=const%20s=Date.now();while(Date.now()-s<10000){}_resolve(1)",
	)
	defer reply_destroy(&finite)

	if !testing.expectf(
		t,
		finite.status != 200,
		"10 s of script outlived a 200 ms CPU budget: %s",
		describe(finite),
	) {
		return
	}

	testing.expectf(
		t,
		reply_header(finite, HEADER_ERROR) == "page_killed",
		"10 s of script under a 200 ms CPU budget: want page_killed: %s",
		describe(finite),
	)

	r := render(s.server.port, origin.port, "/spin", "&timeout=30000")
	defer reply_destroy(&r)
	testing.expectf(
		t,
		r.status == 500 && reply_header(r, HEADER_ERROR) == "page_killed",
		"want page_killed: %s",
		describe(r),
	)
	testing.expectf(t, strings.contains(r.body, "CPU budget"), "the kill's reason is missing: %q", r.body)

	after := render(s.server.port, origin.port, "/a")
	defer reply_destroy(&after)
	testing.expectf(t, after.status == 200, "the worker did not serve on after the kill: %s", describe(after))
}

// A document its script emptied is a document: 200 with nothing in it, not capture_failed.
@(test)
serve_answers_an_emptied_document :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	r := render(s.server.port, origin.port, "/empty")
	defer reply_destroy(&r)
	testing.expectf(
		t,
		r.status == 200 && reply_header(r, "Content-Length") == "0" && r.body == "",
		"an emptied document: want 200 and no body: %s",
		describe(r),
	)
}

// The proxy fixture's credentials, `u:p`, as Basic.
@(private = "file")
PROXY_AUTH :: "Proxy-Authorization: Basic dTpw\r\n"

// A fixture HTTP proxy: it answers absolute-form requests itself (a document with an
// external script, /s.js, and a script that fetches /data; /s.js; and /data naming the
// target it was asked for), answers CONNECT with 200 and then closes (no TLS server
// behind it: the handshake fails), and answers 407 to a request without PROXY_AUTH. It
// records the last CONNECT request line.
@(private = "file")
Proxy_Fixture :: struct {
	listener:     net.TCP_Socket,
	port:         int,
	thread:       ^thread.Thread,
	mutex:        sync.Mutex,
	last_connect: [256]byte,
	connect_len:  int,
}

@(private = "file")
proxy_start :: proc(t: ^testing.T) -> (p: ^Proxy_Fixture, ok: bool) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if !testing.expectf(t, err == nil, "fixture proxy: listen: %v", err) {
		return nil, false
	}

	endpoint, _ := net.bound_endpoint(listener)
	p = new(Proxy_Fixture, runtime.heap_allocator())
	p.listener = listener
	p.port = endpoint.port
	p.thread = thread.create_and_start_with_poly_data(p, proxy_serve)
	return p, true
}

@(private = "file")
proxy_stop :: proc(p: ^Proxy_Fixture) {
	net.shutdown(p.listener, .Both)
	thread.join(p.thread)
	thread.destroy(p.thread)
	net.close(p.listener)
	free(p, runtime.heap_allocator())
}

@(private = "file")
proxy_last_connect :: proc(p: ^Proxy_Fixture) -> string {
	sync.guard(&p.mutex)
	return strings.clone(string(p.last_connect[:p.connect_len]), context.temp_allocator)
}

@(private = "file")
proxy_serve :: proc(p: ^Proxy_Fixture) {
	for {
		client, _, err := net.accept_tcp(p.listener)

		if err != nil {
			return
		}

		request: [4096]byte
		n := 0
		for !strings.contains(string(request[:n]), "\r\n\r\n") {
			got, rerr := net.recv_tcp(client, request[n:])

			if rerr != nil || got == 0 || n + got == len(request) {
				break
			}

			n += got
		}

		head := string(request[:n])
		line := strings.truncate_to_byte(head, '\r')
		method, _, after_method := strings.partition(line, " ")
		target, _, _ := strings.partition(after_method, " ")
		out: [1024]byte
		body: [512]byte
		response: string

		if method == "CONNECT" {
			sync.lock(&p.mutex)
			p.connect_len = copy(p.last_connect[:], line)
			sync.unlock(&p.mutex)
		}

		switch {
		case !strings.contains(head, PROXY_AUTH):
			response = "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
		case method == "CONNECT":
			response = "HTTP/1.1 200 Connection established\r\n\r\n"
		case strings.has_suffix(target, "/s.js"):
			text := `document.getElementById('s').textContent = 'proxied script';`
			response = fmt.bprintf(
				out[:],
				"HTTP/1.1 200 OK\r\nContent-Type: text/javascript\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
				len(text),
				text,
			)
		case strings.has_suffix(target, "/data"):
			text := fmt.bprintf(body[:], "proxied %s", target)
			response = fmt.bprintf(
				out[:],
				"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
				len(text),
				text,
			)
		case:
			text :=
				`<!doctype html><body><p id="s">pending</p><script src="/s.js"></script>` +
				`<p id="f">pending</p><script>fetch('http://127.0.0.1:1/data')` +
				`.then((r) => r.text()).then((t) => { document.getElementById('f').textContent = t; })` +
				`.catch(() => {})</script></body>`
			response = fmt.bprintf(
				out[:],
				"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
				len(text),
				text,
			)
		}

		net.send_tcp(client, transmute([]byte)response)
		net.close(client)
	}
}

// proxy_param is `&proxy=http://<credentials>@127.0.0.1:<port>`, encoded.
@(private = "file")
proxy_param :: proc(credentials: string, port: int) -> string {
	url := fmt.tprintf("http://%s@127.0.0.1:%d", credentials, port)
	return fmt.tprintf("&proxy=%s", net.percent_encode(url, context.temp_allocator))
}

// A request with `proxy` goes through it: the document in absolute-form with the
// credentials, the page's own fetch() and `<script src>` too (the target's port is 1,
// where nothing listens, so nothing went direct), and an https target through CONNECT
// with the credentials. A proxy that wants other credentials, or cannot be reached, is
// proxy_failed — not navigation_failed.
@(test)
serve_routes_through_a_proxy :: proc(t: ^testing.T) {
	px, ok := proxy_start(t)

	if !ok {
		return
	}

	defer proxy_stop(px)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	via := proxy_param("u:p", px.port)
	doc := net.percent_encode("http://127.0.0.1:1/doc", context.temp_allocator)
	secure := net.percent_encode("https://example.test/x", context.temp_allocator)

	r := request(port, fmt.tprintf("/render?url=%s%s", doc, via))
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "through the proxy: %s", describe(r))
	testing.expect_value(t, element_text(r.body, "f"), "proxied http://127.0.0.1:1/data")
	testing.expect_value(t, element_text(r.body, "s"), "proxied script")

	tls := request(port, fmt.tprintf("/render?url=%s%s", secure, via))
	defer reply_destroy(&tls)
	testing.expect_value(t, proxy_last_connect(px), "CONNECT example.test:443 HTTP/1.1")
	testing.expectf(
		t,
		tls.status == 502 && reply_header(tls, HEADER_ERROR) == "navigation_failed",
		"no TLS server behind the tunnel: %s",
		describe(tls),
	)

	wrong := proxy_param("u:x", px.port)
	for target in ([]string{doc, secure}) {
		denied := request(port, fmt.tprintf("/render?url=%s%s", target, wrong))
		defer reply_destroy(&denied)
		testing.expectf(
			t,
			denied.status == 502 && reply_header(denied, HEADER_ERROR) == "proxy_failed",
			"%s with the wrong credentials: %s",
			target,
			describe(denied),
		)
	}

	gone := request(port, fmt.tprintf("/render?url=%s&proxy=http%%3A%%2F%%2F127.0.0.1%%3A1", doc))
	defer reply_destroy(&gone)
	testing.expectf(
		t,
		gone.status == 502 && reply_header(gone, HEADER_ERROR) == "proxy_failed",
		"an unreachable proxy: %s",
		describe(gone),
	)

	bad := request(port, fmt.tprintf("/render?url=%s&proxy=socks5%%3A%%2F%%2Fx", doc))
	defer reply_destroy(&bad)
	testing.expectf(t, bad.status == 400, "a socks proxy: %s", describe(bad))
}

// The proxy of the request that first names a session is the session's for its life:
// later requests without `proxy` go through it, their pages' own requests included. A
// request with another one uses that for itself and its page, and changes nothing for
// the next. A session first named without one is direct, and stays so.
@(test)
serve_session_keeps_its_proxy :: proc(t: ^testing.T) {
	px, ok := proxy_start(t)

	if !ok {
		return
	}

	defer proxy_stop(px)
	s, started := serve_start(t, {threads = 1})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	via := proxy_param("u:p", px.port)
	GONE :: "&proxy=http%3A%2F%2F127.0.0.1%3A1"
	doc := net.percent_encode("http://127.0.0.1:1/doc", context.temp_allocator)

	// `error` is "" for a page proxied whole: the document, its fetch() and its script.
	steps := [?]struct {
		extra: string,
		error: string,
	} {
		{fmt.tprintf("&session=pinned%s", via), ""},
		{"&session=pinned", ""},
		{"&session=pinned" + GONE, "proxy_failed"},
		{"&session=pinned", ""},
		{"&session=direct", "navigation_failed"},
		{fmt.tprintf("&session=direct%s", via), ""},
		{"&session=direct", "navigation_failed"},
	}

	for step in steps {
		r := request(port, fmt.tprintf("/render?url=%s%s", doc, step.extra))
		defer reply_destroy(&r)
		testing.expectf(
			t,
			reply_header(r, HEADER_ERROR) == step.error,
			"%s: want %q: %s",
			step.extra,
			step.error,
			describe(r),
		)

		if step.error == "" {
			fetched := element_text(r.body, "f")
			testing.expectf(t, fetched == "proxied http://127.0.0.1:1/data", "%s: fetch(): %s", step.extra, r.body)
			testing.expectf(t, element_text(r.body, "s") == "proxied script", "%s: <script src>: %s", step.extra, r.body)
		}
	}
}
