// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere).
#+build linux
package larva_adapters

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// The harness the serve_*_test.odin files share: the fixture origin and its documents,
// a server on its own thread, and a loopback HTTP client.
//
// `lava serve` end to end (pkg/adapters, #15): a server on its own thread, driven over a
// loopback socket, fetching from a fixture origin on another. The adapter's contract —
// parameter names, error codes, metadata headers — is its own (serve_contract.odin:
// #15 keeps production's names private), so these tests are its oracle (CLAUDE.md §6);
// the documents are checked for what their scripts did, not against a recording.

// The fixture origin's documents, by path. Each is served whole with Connection: close.
@(private = "file")
FIXTURES := [?]struct {
	path: string,
	body: string,
}{
	// An inline script rewrites #x, and `load` schedules #late 30 ms later: a capture at
	// load lacks it, a selector wait for it has it.
	{
		"/a",
		`<!doctype html><html><head><title>t</title></head><body><p id="x">static</p><script>` +
		`document.getElementById('x').textContent = 'js ran at ' + location.pathname;` +
		`addEventListener('load', () => setTimeout(() => {` +
		`const d = document.createElement('div'); d.id = 'late'; document.body.appendChild(d); }, 30));` +
		`</script></body></html>`,
	},
	// Never idle, so never `load`: only the timeout ends it.
	{"/interval", `<!doctype html><script>setInterval(() => {}, 20)</script>`},
	// One synchronous entry that never returns: only the CPU budget ends it.
	{"/spin", `<!doctype html><script>for (;;) {}</script>`},
	// 500 ms of wall time in one top-level script, CPU or not; #t says when it ran.
	{
		"/wall",
		`<!doctype html><body><p id="t"></p><script>const s = Date.now(); while (Date.now() - s < 500) {}` +
		`document.getElementById('t').textContent = 'ran ' + s + ' ' + Date.now() + ' end';</script></body>`,
	},
	// An infinite feed: each scroll that reaches the bottom appends a page of 80 items
	// (taller than the viewport), up to 4 pages. Only scrolling loads past the first.
	{
		"/feed",
		`<!doctype html><body><div id="list"></div><script>` +
		`let pages = 0; const list = document.getElementById('list');` +
		`const more = () => { pages++; for (let i = 0; i < 80; i++) {` +
		`const d = document.createElement('div'); d.className = 'item'; d.textContent = 'item ' + pages + '.' + i;` +
		`list.appendChild(d); } };` +
		`more(); addEventListener('scroll', () => {` +
		`if (pages < 4 && scrollY + innerHeight >= document.documentElement.scrollHeight - 10) more(); });` +
		`</script></body>`,
	},
	// `load` waits 300 ms for a timer: a request that is in flight for a while.
	{"/slow", `<!doctype html><script>setTimeout(() => { document.body.id = 'slow-done'; }, 300)</script>`},
	// The DOM write comes from a parser-blocking script fetched from this origin; the
	// inline script after it sees its effect, so the parser waited for it.
	{
		"/ext",
		`<!doctype html><body><p id="x">static</p><script src="ext.js"></script>` +
		`<script>document.body.setAttribute('data-after', document.getElementById('x').textContent);</script></body>`,
	},
	{"/ext.js", `document.getElementById('x').textContent = 'external ran';`},
	// A parser-blocking script the origin writes per request (origin_serve's /whoami.js): #sub
	// says which cookies the script's request carried.
	{"/sub", `<!doctype html><body><p id="sub">none</p><script src="whoami.js"></script></body>`},
	// An SPA: `load` starts a fetch, whose answer starts an XMLHttpRequest, each rendering
	// what it got. A capture at load has neither; a network-idle wait has both.
	{
		"/spa",
		`<!doctype html><body><p id="out">empty</p><script>` +
		`addEventListener('load', () => fetch('/data').then((r) => r.text()).then((t) => {` +
		`document.getElementById('out').textContent = t;` +
		`const x = new XMLHttpRequest(); x.open('GET', '/more');` +
		`x.onload = () => { const d = document.createElement('div'); d.id = 'more';` +
		`d.textContent = x.responseText; document.body.appendChild(d); }; x.send(); }));` +
		`</script></body>`,
	},
	// The document's script takes every node out of it, itself included.
	{"/empty", `<!doctype html><script>while (document.firstChild) document.firstChild.remove()</script>`},
	// Serializes to more than a socket's buffers hold, so a client that does not read keeps
	// its response unwritten.
	{"/big", `<!doctype html><body><script>document.body.textContent = 'x'.repeat(1 << 25)</script></body>`},
	// Answered after ORIGIN_SLOW_MS: a request that stays in flight for a while.
	{"/data", "data-from-fetch"},
	{"/more", "more-from-xhr"},
	// Never network-idle: a request is always in flight.
	{"/poll", `<!doctype html><script>setInterval(() => fetch('/data'), 40)</script>`},
	// An async script slower than the page: it delays `load`, so it runs `interactive`.
	{
		"/async-script",
		`<!doctype html><body><p id="out">empty</p><script async src="slow.js"></script>` +
		`<script>setInterval(() => {}, 20)</script></body>`,
	},
	// A script inserted at `load`: only its fetch, in flight, holds a network-idle wait.
	{
		"/late-script",
		`<!doctype html><body><p id="out">empty</p><script>setInterval(() => {}, 20);` +
		`addEventListener('load', () => { const s = document.createElement('script'); s.src = 'slow.js';` +
		`document.body.appendChild(s); });</script></body>`,
	},
	// Answered after ORIGIN_SLOW_MS, like /data.
	{"/slow.js", `document.getElementById('out').textContent = 'script ran ' + document.readyState;`},
	// The actions DSL's page: a counter a click increments (recording the event order it
	// saw and, from a 0 ms timer, what a settled loop shows), an input echoed on `change`,
	// a select whose pick is echoed, a #lazy element a click inserts 80 ms later (only a
	// waitFor sees it), a fetch a click starts (only a network-idle settle sees its
	// answer), and a link and a submit button that would navigate.
	{
		"/actions",
		`<!doctype html><body><button id="inc">+</button><p id="count">0</p><p id="order"></p>` +
		`<p id="settled"></p><input id="name"><p id="echo"></p><p id="typed"></p>` +
		`<select id="pick"><option value="a">A</option><option value="b">B</option></select><p id="picked"></p>` +
		`<button id="load">load</button><p id="out">empty</p><input id="ok" type="checkbox"><p id="checked"></p>` +
		`<a id="away" href="/elsewhere">away</a><a id="frag" href="#top">top</a>` +
		`<form id="f" action="/submit"><button id="go">go</button></form><script>` +
		`const $ = (id) => document.getElementById(id); let n = 0; const order = [];` +
		`for (const t of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'])` +
		`$('inc').addEventListener(t, (e) => order.push(t + (e.bubbles ? '' : '!nobubble')));` +
		`$('inc').addEventListener('click', () => { $('count').textContent = String(++n);` +
		`$('order').textContent = order.join(','); order.length = 0;` +
		`setTimeout(() => { $('settled').textContent = String(n); }, 0);` +
		`setTimeout(() => { if (!$('lazy')) { const d = document.createElement('p'); d.id = 'lazy';` +
		`d.textContent = 'lazy'; document.body.appendChild(d); } }, 80); });` +
		`$('name').addEventListener('input', () => { $('typed').textContent = 'input:' + $('name').value; });` +
		`document.addEventListener('change', (e) => {` +
		`if (e.target === $('name')) $('echo').textContent = 'changed:' + e.target.value; });` +
		`$('pick').addEventListener('change', () => { $('picked').textContent = $('pick').value; });` +
		`$('load').addEventListener('click', () => fetch('/data').then((r) => r.text())` +
		`.then((t) => { $('out').textContent = t; }));` +
		`$('ok').addEventListener('change', () => { $('checked').textContent = String($('ok').checked); });` +
		`</script></body>`,
	},
}

// How long the fixture origin sits on /data and /slow.js before answering.
@(private)
ORIGIN_SLOW_MS :: 150

@(private)
Origin :: struct {
	listener: net.TCP_Socket,
	port:     int,
	thread:   ^thread.Thread,
	// Responses sent, so far: a test waits on it to know a request got past navigation.
	served:   int,
}

@(private)
origin_start :: proc(t: ^testing.T) -> (o: ^Origin, ok: bool) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if !testing.expectf(t, err == nil, "fixture origin: listen: %v", err) {
		return nil, false
	}

	endpoint, _ := net.bound_endpoint(listener)
	o = new(Origin, runtime.heap_allocator())
	o.listener = listener
	o.port = endpoint.port
	o.thread = thread.create_and_start_with_poly_data(o, origin_serve)
	return o, true
}

// origin_wait_served waits until the origin has sent `n` responses, or 10 s.
@(private)
origin_wait_served :: proc(o: ^Origin, n: int) -> bool {
	start := time.tick_now()
	for sync.atomic_load(&o.served) < n {
		if time.tick_since(start) > 10 * time.Second {
			return false
		}

		// A poll interval, not a wait for something: the condition is the atomic
		// `served` above, and 2 ms bounds how late it is seen.
		time.sleep(2 * time.Millisecond)
	}
	return true
}

@(private)
origin_stop :: proc(o: ^Origin) {
	// Wakes the accept the origin's thread is blocked in.
	net.shutdown(o.listener, .Both)
	thread.join(o.thread)
	thread.destroy(o.thread)
	net.close(o.listener)
	free(o, runtime.heap_allocator())
}

// origin_serve answers one request per connection: /go/<path> redirects to <path>,
// /login sets cookies, /whoami echoes the Cookie header it got (/whoami.js as a script that
// writes it into #sub), any other path is a FIXTURES entry or a 404. It allocates nothing:
// its thread runs in the default context, outside the tests' tracking.
@(private = "file")
origin_serve :: proc(o: ^Origin) {
	for {
		client, _, err := net.accept_tcp(o.listener)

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

		line := strings.truncate_to_byte(string(request[:n]), '\r')
		_, _, after_method := strings.partition(line, " ")
		target, _, _ := strings.partition(after_method, " ")
		_, has_cookie, cookie_rest := strings.partition(string(request[:n]), "\r\nCookie: ")
		sent_cookie := strings.truncate_to_byte(cookie_rest, '\r') if has_cookie != "" else ""
		head: [512]byte
		echo: [1024]byte
		body := ""
		response: string

		if target == "/login" {
			// An HttpOnly cookie the page cannot see, one it can, and one the page's own
			// script sets: all three must reach the session's next request.
			body = `<!doctype html><script>document.cookie = 'pg=p1; path=/'</script>`
			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 200 OK\r\nSet-Cookie: sid=s1; Path=/; HttpOnly\r\nSet-Cookie: vis=v1; Path=/\r\n" +
				"Content-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
			)
		} else if target == "/whoami" {
			body = fmt.bprintf(
				echo[:],
				`<!doctype html><body><p id="hdr">%s</p><p id="js"></p><script>` +
				`document.getElementById('js').textContent = 'js:' + document.cookie</script></body>`,
				sent_cookie,
			)
			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
			)
		} else if target == "/whoami.js" {
			// The cookie names and values the tests use need no escaping in a JS string.
			body = fmt.bprintf(echo[:], `document.getElementById('sub').textContent = 'sub:%s';`, sent_cookie)
			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 200 OK\r\nContent-Type: text/javascript\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
			)
		} else if strings.has_prefix(target, "/go/") {
			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 302 Found\r\nLocation: %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
				target[len("/go"):],
			)
		} else {
			if target == "/data" || target == "/slow.js" {
				time.sleep(ORIGIN_SLOW_MS * time.Millisecond)
			}

			status := "404 Not Found"
			for f in FIXTURES {
				if f.path == target {
					status = "200 OK"
					body = f.body
				}
			}
			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				status,
				len(body),
			)
		}

		net.send_tcp(client, transmute([]byte)response)
		net.send_tcp(client, transmute([]byte)body)
		net.close(client)
		sync.atomic_add(&o.served, 1)
	}
}

// A server under test, running on its own thread.
@(private)
Served :: struct {
	server: Server,
	thread: ^thread.Thread,
}

@(private)
serve_start :: proc(t: ^testing.T, cfg: Server_Config) -> (s: ^Served, ok: bool) {
	cfg := cfg
	cfg.listen = "127.0.0.1:0"
	s = new(Served, runtime.heap_allocator())

	if err := server_init(&s.server, cfg); err != "" {
		testing.expectf(t, false, "server_init: %s", err)
		free(s, runtime.heap_allocator())
		return nil, false
	}

	s.thread = thread.create_and_start_with_poly_data(&s.server, server_run)
	return s, true
}

// serve_stop asks for a graceful stop, waits for server_run to return, and destroys.
@(private)
serve_stop :: proc(s: ^Served) {
	server_stop(&s.server)
	thread.join(s.thread)
	thread.destroy(s.thread)
	server_destroy(&s.server)
	free(s, runtime.heap_allocator())
}

// Reply is one response as the client read it, up to the server's close. `raw` is on
// the heap (a reply may be read on another thread); the views alias it.
@(private)
Reply :: struct {
	ok:      bool,
	status:  int,
	head:    string,
	body:    string,
	raw:     string,
	elapsed: time.Duration,
}

@(private)
reply_header :: proc(r: Reply, name: string) -> string {
	lines := r.head
	for line in strings.split_lines_iterator(&lines) {
		k, _, v := strings.partition(line, ": ")

		if strings.equal_fold(k, name) {
			return strings.trim_right(v, "\r")
		}
	}

	return ""
}

@(private)
reply_destroy :: proc(r: ^Reply) {
	delete(r.raw, runtime.heap_allocator())
	r^ = {}
}

@(private)
describe :: proc(r: Reply) -> string {
	return fmt.tprintf("status %d, error %q, body %q", r.status, reply_header(r, HEADER_ERROR), r.body)
}

// request sends `GET <target>` (or another method) and reads to EOF.
@(private)
request :: proc(port: int, target: string, method := "GET") -> (r: Reply) {
	start := time.tick_now()
	sock, err := net.dial_tcp_from_endpoint({net.IP4_Loopback, port})

	if err != nil {
		return
	}

	defer net.close(sock)
	line := fmt.aprintf("%s %s HTTP/1.1\r\nHost: test\r\n\r\n", method, target, allocator = runtime.heap_allocator())
	defer delete(line, runtime.heap_allocator())
	net.send_tcp(sock, transmute([]byte)line)
	buf := make([dynamic]byte, 0, 4096, runtime.heap_allocator())
	chunk: [4096]byte
	for {
		n, rerr := net.recv_tcp(sock, chunk[:])

		if rerr != nil || n == 0 {
			break
		}

		append(&buf, ..chunk[:n])
	}

	r.elapsed = time.tick_since(start)
	r.raw = string(buf[:])
	head, sep, body := strings.partition(r.raw, "\r\n\r\n")

	if sep == "" {
		return
	}

	status_line, _, _ := strings.partition(head, "\r\n")
	_, _, code := strings.partition(status_line, " ")
	r.status, _ = strconv.parse_int(code[:min(3, len(code))], 10)
	r.head = head
	r.body = body
	r.ok = r.status != 0
	return
}

@(private)
render :: proc(port, origin: int, path: string, extra := "") -> Reply {
	url := fmt.tprintf("http://127.0.0.1:%d%s", origin, path)
	return request(port, fmt.tprintf("/render?url=%s%s", net.percent_encode(url, context.temp_allocator), extra))
}

@(private)
actions_param :: proc(json: string, extra := "") -> string {
	return fmt.tprintf("&actions=%s%s", net.percent_encode(json, context.temp_allocator), extra)
}

@(private)
Parallel :: struct {
	port, origin: int,
	path:         string,
	reply:        Reply,
}

@(private)
parallel_render :: proc(p: ^Parallel) {
	url := fmt.aprintf("http://127.0.0.1:%d%s", p.origin, p.path, allocator = runtime.heap_allocator())
	defer delete(url, runtime.heap_allocator())
	target := fmt.aprintf("/render?url=%s", url, allocator = runtime.heap_allocator())
	defer delete(target, runtime.heap_allocator())
	p.reply = request(p.port, target)
}

// element_text returns what the serialized document holds between `<p id="<id>">` and
// the next `</p>`, or "<missing>".
@(private)
element_text :: proc(body, id: string) -> string {
	open := fmt.tprintf(`<p id="%s">`, id)
	at := strings.index(body, open)

	if at < 0 {
		return "<missing>"
	}

	rest := body[at + len(open):]
	return rest[:max(strings.index(rest, "</p>"), 0)]
}
