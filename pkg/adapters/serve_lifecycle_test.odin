// Linux-only: `lava serve` runs its pages on the page dispatcher (serve_other.odin
// refuses to start elsewhere).
#+build linux
package larva_adapters

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

// The server itself: concurrency, refusals, allocator pairing and a graceful stop.

// Requests run on the dispatcher's threads side by side: four pages that each hold their
// thread for 500 ms of wall time overlap — every one starts before any ends, which pages
// run one after another can never do, however loaded the machine. A request past
// max_inflight is refused over_capacity at once.
@(test)
serve_runs_requests_on_its_threads_concurrently :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	N :: 4
	s, started := serve_start(t, {threads = N, pages_per_thread = 1})

	if !started {
		return
	}

	// One page per worker first, one after another (ties rotate over the workers): a
	// worker's first page creates its VM, which under load can take long enough to skew
	// the starts this test compares.
	for _ in 0 ..< N {
		warm := render(s.server.port, origin.port, "/a")
		testing.expectf(t, warm.status == 200, "warm-up: %s", describe(warm))
		reply_destroy(&warm)
	}

	jobs: [N]Parallel
	threads: [N]^thread.Thread
	for &j, i in jobs {
		j = {
			port   = s.server.port,
			origin = origin.port,
			path   = "/wall",
		}
		threads[i] = thread.create_and_start_with_poly_data(&j, parallel_render)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	last_start, first_end := 0, max(int)
	for &j, i in jobs {
		_, _, ran := strings.partition(j.reply.body, "ran ")
		begin_text, _, rest := strings.partition(ran, " ")
		end_text, _, _ := strings.partition(rest, " ")
		begin, begin_ok := strconv.parse_int(begin_text, 10)
		end, end_ok := strconv.parse_int(end_text, 10)
		testing.expectf(t, j.reply.status == 200 && begin_ok && end_ok, "request %d: %s", i, describe(j.reply))
		last_start = max(last_start, begin)
		first_end = min(first_end, end)
		reply_destroy(&j.reply)
	}
	log.infof("%d pages of 500 ms: the last started %d ms before the first ended", N, first_end - last_start)
	testing.expectf(
		t,
		last_start < first_end,
		"the last of %d pages started %d ms after the first ended: they did not run side by side",
		N,
		last_start - first_end,
	)
	serve_stop(s)

	// max_inflight 1: the first request holds the only slot for the 300 ms of its page.
	capped, capped_started := serve_start(t, {threads = 1, max_inflight = 1})

	if !capped_started {
		return
	}

	defer serve_stop(capped)
	served := sync.atomic_load(&origin.served)
	holder := Parallel {
		port   = capped.server.port,
		origin = origin.port,
		path   = "/slow",
	}
	th := thread.create_and_start_with_poly_data(&holder, parallel_render)
	testing.expect(t, origin_wait_served(origin, served + 1), "the holder never reached the origin")
	refused := render(capped.server.port, origin.port, "/a")
	defer reply_destroy(&refused)
	thread.join(th)
	thread.destroy(th)
	defer reply_destroy(&holder.reply)
	testing.expectf(t, holder.reply.status == 200, "the holder: %s", describe(holder.reply))
	testing.expectf(
		t,
		refused.status == 503 && reply_header(refused, HEADER_ERROR) == "over_capacity",
		"want over_capacity: %s",
		describe(refused),
	)
}

// What the contract does not serve is refused with its code: an unknown parameter (a
// feature the caller must take elsewhere), a missing url, a wrong path or method, a
// wrong token, an origin that cannot be reached.
@(test)
serve_refuses_what_it_does_not_serve :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 1, token = "sesame"})

	if !started {
		return
	}

	defer serve_stop(s)
	port := s.server.port
	url := net.percent_encode(fmt.tprintf("http://127.0.0.1:%d/a", origin.port), context.temp_allocator)
	cases := [?]struct {
		method, target, code: string,
		status:               int,
	} {
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&screenshot=1", url), "unsupported", 501},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&wait=domcontentloaded", url), "unsupported", 501},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&idle_ms=100", url), "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&wait=networkidle&idle_ms=0", url), "bad_request", 400},
		{"GET", "/render?token=sesame", "bad_request", 400},
		{"GET", "/render?url=ftp%3A%2F%2Fx&token=sesame", "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&timeout=0", url), "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&url=%s", url, url), "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&result=script", url), "bad_request", 400},
		// Not percent-encoded correctly: refused as that, not read as an unknown wait.
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&wait=%%ZZ", url), "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s&token=sesame&%%ZZ=1", url), "bad_request", 400},
		{"GET", fmt.tprintf("/render?url=%s", url), "unauthorized", 401},
		{"GET", fmt.tprintf("/render?url=%s&token=open", url), "unauthorized", 401},
		{"GET", "/other", "not_found", 404},
		{"POST", fmt.tprintf("/render?url=%s&token=sesame", url), "method_not_allowed", 405},
		{"GET", "/render?url=http%3A%2F%2F127.0.0.1%3A1%2F&token=sesame", "navigation_failed", 502},
	}
	for c in cases {
		r := request(port, c.target, c.method)
		defer reply_destroy(&r)
		testing.expectf(
			t,
			r.status == c.status && reply_header(r, HEADER_ERROR) == c.code,
			"%s %s: want %d %s: %s",
			c.method,
			c.target,
			c.status,
			c.code,
			describe(r),
		)
	}

	r := request(port, fmt.tprintf("/render?url=%s&token=sesame", url))
	defer reply_destroy(&r)
	testing.expectf(t, r.status == 200, "the right token: %s", describe(r))
}

// Everything the server owns — connections, requests, navigations, jobs, the dispatcher
// and every page's state and Result — goes through the allocator it was given and comes
// back: none outstanding and no bad free once server_destroy returns, whatever way each
// request ended.
@(test)
serve_allocations_pair_through_its_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	// Recorded, not a panic: a bad free must fail this test, not the whole run.
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	s, started := serve_start(t, {threads = 2, cpu_budget_ms = 200, allocator = mem.tracking_allocator(&track)})

	if !started {
		return
	}

	port := s.server.port
	ends := [?]struct {
		path, extra: string,
		status:      int,
	} {
		{"/go/a", "&selector=%23late", 200},
		{"/a", "&result=script&script=_resolve(document.title)", 200},
		{"/a", "&script=throw%20new%20Error('x'.repeat(64))", 500},
		{"/interval", "&timeout=200", 504},
		{"/spin", "", 500},
		{"/a", "&selector=%23never", 500},
		{"/a", "&selector=%5B%5B", 400},
		{"/a", "&nope=1", 501},
		// A session's jar outlives its request (freed by server_destroy); a request's own
		// goes with it.
		{"/login", "&session=x&cookies=a%3D1", 200},
		{"/login", "&cookies=a%3D1", 200},
		// Tried on a copy of the session's jar first (seed_refusal).
		{"/login", "&session=x&cookies=b%3D1", 200},
		{"/a", "&cookies=__Host-x%3D1", 400},
		// The proxy is parsed, cloned into the transfer and freed with both.
		{"/a", "&proxy=http%3A%2F%2Fu%3Ap%40127.0.0.1%3A1", 502},
		// The actions' results, and a failed action's message, are the job's until the
		// answer is written; a timeout in the middle of the list leaves none.
		{
			"/actions",
			actions_param(`[{"type":"click","selector":"#inc"},{"type":"eval","script":"return 'x'.repeat(64)"}]`),
			200,
		},
		{"/actions", actions_param(`[{"type":"click","selector":"#missing"}]`), 500},
		{"/actions", actions_param(`[{"type":"click","selector":"#away"}]`), 501},
		{"/actions", actions_param(`[{"type":"wait","ms":5000}]`, "&timeout=200"), 504},
		{"/actions", actions_param(`[{"type":"click","selector":"#inc","x":[1,{"y":2}]}]`), 400},
	}
	for e in ends {
		r := render(port, origin.port, e.path, e.extra)
		testing.expectf(t, r.status == e.status, "%s%s: want %d: %s", e.path, e.extra, e.status, describe(r))
		reply_destroy(&r)
	}
	nav := request(port, "/render?url=http%3A%2F%2F127.0.0.1%3A1%2F")
	testing.expectf(t, nav.status == 502, "unreachable origin: %s", describe(nav))
	reply_destroy(&nav)
	serve_stop(s)

	sync.lock(&track.mutex)
	outstanding := len(track.allocation_map)
	bad := len(track.bad_free_array)
	sync.unlock(&track.mutex)
	testing.expect(
		t,
		track.total_allocation_count > 0,
		"nothing went through the server's allocator: the test proves nothing",
	)
	testing.expectf(t, outstanding == 0, "the server leaked %d allocations on its allocator", outstanding)
	testing.expectf(t, bad == 0, "the server made %d bad free(s) on its allocator", bad)
}

// A stop is graceful: the request in flight is answered, the listener is closed at once
// (a new connection is refused), and server_run returns once the last answer is out.
// That it also gives back every descriptor it opened is the one-thread census half,
// serve_stops_gracefully_and_releases_everything_census (serve_serial_test.odin).
@(test)
serve_stops_gracefully_and_releases_everything :: proc(t: ^testing.T) {
	origin, ok := origin_start(t)

	if !ok {
		return
	}

	defer origin_stop(origin)
	for round in 0 ..< 2 {
		s, started := serve_start(t, {threads = 2})

		if !started {
			return
		}

		port := s.server.port
		inflight := Parallel {
			port   = port,
			origin = origin.port,
			path   = "/slow",
		}
		served := sync.atomic_load(&origin.served)
		th := thread.create_and_start_with_poly_data(&inflight, parallel_render)
		// Past navigation: the request is admitted, its page about to run.
		testing.expect(t, origin_wait_served(origin, served + 1), "the request never reached the origin")
		server_stop(&s.server)
		thread.join(s.thread)
		thread.destroy(s.thread)
		thread.join(th)
		thread.destroy(th)
		testing.expectf(
			t,
			inflight.reply.status == 200 && strings.contains(inflight.reply.body, `id="slow-done"`),
			"round %d: the request in flight at the stop: %s",
			round,
			describe(inflight.reply),
		)
		reply_destroy(&inflight.reply)
		late := request(port, "/render?url=http%3A%2F%2F127.0.0.1%2F")
		testing.expectf(t, !late.ok, "round %d: a connection after the stop was answered: %s", round, describe(late))
		reply_destroy(&late)
		server_destroy(&s.server)
		free(s, runtime.heap_allocator())
	}
}
