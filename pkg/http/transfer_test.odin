#+build linux
package larva_http

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import eventloop "lava:pkg/eventloop"
import net_session "lava:pkg/session"

// fetch() end to end: a loopback server (serve_fixtures) sends the content-coding fixtures,
// and the tests drive the transfer through the event loop. Where the decode runs, and
// what destroying the loop under a fetch does, are this client's own and have no oracle.

// fetch() decodes the final response's body: a real request to a loopback server sending
// the recorded fixtures with their Content-Encoding comes back with the bytes Chrome
// decoded, or fails where Chrome failed. 127.0.0.1 is a secure context, so br is offered
// and accepted.
@(test)
fetch_decodes_the_response_body :: proc(t: ^testing.T) {
	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	// `redirect` answers 302 to /br/br, its own body gzip-encoded as servers that compress
	// every text/html response send it: the coding is the redirect's, not the final one's.
	cases := [?]struct {
		name:     string,
		encoding: string,
	}{{"gzip", "gzip"}, {"br", "br"}, {"gzip-corrupt", "gzip"}, {"br/br", "redirect"}}

	for c in cases {
		resp: Response
		loop: eventloop.Loop
		eventloop.init(&loop, real_time = true)
		url := fmt.tprintf("http://127.0.0.1:%d/%s/%s", server.port, c.encoding, c.name)
		err := fetch(&loop, {url = url}, keep_response, &resp)
		testing.expectf(t, err == .None, "%s: fetch: %v", c.name, err)
		eventloop.run(&loop)
		eventloop.destroy(&loop)
		defer response_destroy(&resp)
		name := c.name[strings.last_index_byte(c.name, '/') + 1:]

		if want, ok := find_fixture(strings.concatenate({name, ".out"}, context.temp_allocator)); ok {
			testing.expectf(t, resp.error == .None, "fetch %s: want the body Chrome decoded, got %v", c.name, resp.error)
			testing.expectf(
				t,
				bytes.equal(resp.body[:], want),
				"fetch %s: want %q, got %d bytes %q",
				c.name,
				clip(want),
				len(resp.body),
				clip(resp.body[:]),
			)
		} else {
			testing.expectf(t, resp.error == .Decoding, "fetch %s: Chrome failed it, got %v", c.name, resp.error)
			// A failed response carries the error and the URL, nothing of what was received.
			testing.expectf(
				t,
				resp.status == 0 && len(resp.headers) == 0 && len(resp.body) == 0,
				"fetch %s: failed, yet status %d, %d headers, %d body bytes",
				c.name,
				resp.status,
				len(resp.headers),
				len(resp.body),
			)
		}

		if c.encoding == "redirect" {
			testing.expectf(t, resp.redirects == 1, "fetch %s: want 1 redirect, got %d", c.name, resp.redirects)
		}
	}
}

// Decoding runs off the loop thread with the transfer's timer still armed: a timeout that
// comes due while the body decodes ends the fetch with .Timeout, and the decode, when it
// returns, frees what it held (the runner fails the test on a leak). Every pool worker is
// kept busy on a Busy_Pool_Gate until the timeout fires, so the decode is still queued when
// the timer expires; decoded on the loop thread, the body would finish first.
@(test)
fetch_times_out_while_the_body_decodes :: proc(t: ^testing.T) {
	// 200, not 50: on a 4-core CI runner the one-at-a-time fixture server answering ten
	// fetches, and the inline decodes behind them, must all land inside it.
	TIMEOUT_MS :: 200

	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	State :: struct {
		resp: Response,
		gate: Busy_Pool_Gate,
	}

	done :: proc(resp: Response, user_data: rawptr) {
		s := cast(^State)user_data
		s.resp = resp
		busy_gate_release(&s.gate)
	}

	state: State
	loop: eventloop.Loop
	eventloop.init(&loop, real_time = true)
	busy_gate_arm(t, &loop, &state.gate)
	watchdog: Busy_Gate_Watchdog
	busy_gate_watch(&watchdog, &state.gate)
	defer {
		busy_gate_release(&state.gate)
		eventloop.destroy(&loop)
	}

	// Above INLINE_DECODE_MAX, so it is the pool's to decode.
	url := fmt.tprintf("http://127.0.0.1:%d/gzip/gzip-incompressible", server.port)
	err := fetch(&loop, {url = url, timeout_ms = TIMEOUT_MS}, done, &state)
	testing.expectf(t, err == .None, "fetch: %v", err)

	if err != .None {
		busy_gate_release(&state.gate)
	}

	eventloop.run(&loop)
	busy_gate_unwatch(t, &watchdog)
	defer response_destroy(&state.resp)
	testing.expectf(t, state.resp.error == .Timeout, "want Timeout while the body decodes, got %v", state.resp.error)
	testing.expectf(t, len(state.resp.body) == 0, "a timed-out fetch kept %d body bytes", len(state.resp.body))
}

// A small body with one gzip, deflate or zstd coding is decoded on the loop thread, its
// output capped (INLINE_DECODE_MAX, INLINE_OUTPUT_MAX); everything else goes to the pool.
// With every worker kept busy behind Busy_Pool_Gate until all queued cases time out, a body
// sent to the pool times out while one decoded inline finishes immediately. br and a chain
// stay off the loop whatever their size, as does a body over the input bound even when its
// output would fit the cap; a small body whose output passes the cap is handed to the
// pool, which, once free, still decodes it whole from its original bytes.
@(test)
small_single_coding_bodies_decode_on_the_loop_thread :: proc(t: ^testing.T) {
	// 200, not 50: on a 4-core CI runner the one-at-a-time fixture server answering ten
	// fetches, and the inline decodes behind them, must all land inside it.
	TIMEOUT_MS :: 200

	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	Case :: struct {
		target:   string,
		want:     Error,
		want_len: int,
	}

	BATCH_LEN :: 10
	busy_cases := [BATCH_LEN]Case {
		{"gzip/gzip", .None, 20},
		{"deflate/deflate-zlib", .None, 20},
		{"zstd/zstd", .None, 20},
		{"br/br", .Timeout, 0},
		{"deflate,gzip/stack-deflate-gzip", .Timeout, 0},
		{"gzip/limit-gzip", .Timeout, 0},
		// Either side of each inline bound (gen.mjs): 2023 and 2063 bytes in, 16000 and
		// 16896 bytes out.
		{"gzip/inline-input-under", .None, 2000},
		{"gzip/inline-input-over", .Timeout, 0},
		{"gzip/inline-output-under", .None, 16000},
		{"gzip/inline-output-over", .Timeout, 0},
	}

	Batch_Slot :: struct {
		batch: ^Batch_State,
		idx:   int,
	}
	Batch_State :: struct {
		resps:     [BATCH_LEN]Response,
		remaining: int,
		gate:      Busy_Pool_Gate,
	}

	batch_done :: proc(resp: Response, user_data: rawptr) {
		slot := cast(^Batch_Slot)user_data
		slot.batch.resps[slot.idx] = resp
		slot.batch.remaining -= 1

		if slot.batch.remaining == 0 {
			busy_gate_release(&slot.batch.gate)
		}
	}

	batch: Batch_State
	slots: [BATCH_LEN]Batch_Slot
	loop: eventloop.Loop
	eventloop.init(&loop, real_time = true)
	busy_gate_arm(t, &loop, &batch.gate)
	watchdog: Busy_Gate_Watchdog
	busy_gate_watch(&watchdog, &batch.gate)

	for c, i in busy_cases {
		slots[i] = {&batch, i}
		batch.remaining += 1
		url := fmt.tprintf("http://127.0.0.1:%d/%s", server.port, c.target)
		err := fetch(&loop, {url = url, timeout_ms = TIMEOUT_MS}, batch_done, &slots[i])
		testing.expectf(t, err == .None, "%s: fetch: %v", c.target, err)

		if err != .None {
			batch.remaining -= 1
		}
	}

	if batch.remaining == 0 {
		busy_gate_release(&batch.gate)
	}

	eventloop.run(&loop)
	busy_gate_unwatch(t, &watchdog)
	busy_gate_release(&batch.gate)
	eventloop.destroy(&loop)

	for c, i in busy_cases {
		resp := &batch.resps[i]
		testing.expectf(t, resp.error == c.want, "%s, pool busy true: want %v, got %v", c.target, c.want, resp.error)
		testing.expectf(t, len(resp.body) == c.want_len, "%s: want %d bytes, got %d", c.target, c.want_len, len(resp.body))
		response_destroy(resp)
	}

	// Unblocked pool decodes a body exceeding the inline cap cleanly.
	resp: Response
	free_loop: eventloop.Loop
	eventloop.init(&free_loop, real_time = true)
	url := fmt.tprintf("http://127.0.0.1:%d/gzip/limit-gzip", server.port)
	err := fetch(&free_loop, {url = url, timeout_ms = TIMEOUT_MS}, keep_response, &resp)
	testing.expectf(t, err == .None, "gzip/limit-gzip: fetch: %v", err)
	eventloop.run(&free_loop)
	eventloop.destroy(&free_loop)
	testing.expectf(t, resp.error == .None, "gzip/limit-gzip, pool free: want None, got %v", resp.error)
	testing.expectf(t, len(resp.body) == 64 * 1024, "gzip/limit-gzip: want 65536 bytes, got %d", len(resp.body))
	response_destroy(&resp)
}

// Destroying the loop with a fetch in flight finishes it: on_done runs, inside destroy,
// with .Cancelled, and nothing the transfer held is left behind (the runner fails the test
// on a leak). Each case stops the loop at a different point: before it ran, while waiting
// on a stalled server, while the lookup is queued behind busy workers, and while the decode is.
@(test)
destroying_the_loop_cancels_a_fetch_in_flight :: proc(t: ^testing.T) {
	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	Kind :: enum {
		None,
		Stalled,
		Queued_Pool,
	}

	Wait_Stop :: struct {
		kind:     Kind,
		server:   ^Fixture_Server,
		before:   int,
		deadline: time.Time,
	}

	poll_stop :: proc(loop: ^eventloop.Loop, user_data: rawptr) {
		w := cast(^Wait_Stop)user_data
		ready := false

		switch w.kind {
		case .None:
			ready = true
		case .Stalled:
			ready = sync.atomic_load(&w.server.stalled) > w.before
		case .Queued_Pool:
			ready = loop.active_async > eventloop.THREADPOOL_SIZE
		}

		if ready || time.since(w.deadline) > 0 {
			eventloop.begin_force_exit(loop)
			return
		}

		eventloop.set_timeout(loop, poll_stop, 1, w)
	}

	Case :: struct {
		name:      string,
		target:    string,
		busy_pool: bool,
		wait:      Kind,
	}
	cases := [?]Case {
		{"not started", "127.0.0.1:%d/gzip/gzip", false, .None},
		{"awaiting the response", "127.0.0.1:%d/stall/none", false, .Stalled},
		{"resolving", "localhost:%d/gzip/gzip", true, .Queued_Pool},
		{"decoding", "127.0.0.1:%d/gzip/gzip-incompressible", true, .Queued_Pool},
	}

	for c in cases {
		resp := Response {
			error = .None,
			status = -1,
		}
		gate: Busy_Pool_Gate
		loop: eventloop.Loop
		eventloop.init(&loop, real_time = true)

		if c.busy_pool {
			busy_gate_arm(t, &loop, &gate)
		}

		stalled_before := sync.atomic_load(&server.stalled)
		url := fmt.tprintf(strings.concatenate({"http://", c.target}, context.temp_allocator), server.port)
		err := fetch(&loop, {url = url}, keep_response, &resp)
		testing.expectf(t, err == .None, "%s: fetch: %v", c.name, err)

		if c.wait != .None {
			w := Wait_Stop {
				kind     = c.wait,
				server   = &server,
				before   = stalled_before,
				deadline = time.time_add(time.now(), 2 * time.Second),
			}
			eventloop.set_timeout(&loop, poll_stop, 1, &w)
			eventloop.run(&loop)
		}

		testing.expectf(t, resp.status == -1, "%s: the fetch finished before the loop was destroyed", c.name)

		if c.busy_pool {
			// Release Busy_Pool_Gate AFTER close_begin cancelled/disposed the fetch and BEFORE
			// close_finish joins the private worker threads.
			eventloop.close_begin(&loop)
			testing.expectf(t, resp.error == .Cancelled, "%s: want Cancelled from destroy, got %v", c.name, resp.error)
			testing.expectf(t, resp.status == 0, "%s: on_done did not run", c.name)
			busy_gate_release(&gate)
			eventloop.close_finish(&loop)
		} else {
			eventloop.destroy(&loop)
			testing.expectf(t, resp.error == .Cancelled, "%s: want Cancelled from destroy, got %v", c.name, resp.error)
			testing.expectf(t, resp.status == 0, "%s: on_done did not run", c.name)
		}

		response_destroy(&resp)
	}
}

// A decode a worker has already taken when the loop is destroyed is settled by the pool's
// cancel, not its dispose: the worker may still be inside it. The transfer must still get
// .Cancelled, and the body must be freed once the worker lets go. The worker is held
// deterministically, not by timing: the fetch runs with an allocator that parks the first
// large allocation made off the test's thread (the decode's output buffer) until the test
// releases it, and the loop is torn down in its two halves around that release. The loop
// thread never waits for the worker: a 1 ms timer polls the allocator's flag and re-arms
// itself, so the loop keeps reading the body and submitting the decode however slowly the
// machine schedules either thread.
@(test)
destroying_the_loop_cancels_a_decode_a_worker_holds :: proc(t: ^testing.T) {
	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	gate := Parking_Allocator {
		backing     = context.allocator,
		test_thread = sync.current_thread_id(),
		deadline    = time.time_add(time.now(), 10 * time.Second),
	}
	allocator := runtime.Allocator{parking_allocator_proc, &gate}

	// Stops the loop once the worker is parked inside the decode, or at a deadline, so a
	// fetch that never reaches its decode fails the test below instead of hanging it.
	stop :: proc(loop: ^eventloop.Loop, user_data: rawptr) {
		gate := cast(^Parking_Allocator)user_data
		gate.reached = sync.atomic_load(&gate.parked)

		if gate.reached || time.since(gate.deadline) > 0 {
			eventloop.begin_force_exit(loop)
			return
		}

		eventloop.set_timeout(loop, stop, 1, gate)
	}

	resp := Response {
		status = -1,
	}
	loop: eventloop.Loop
	eventloop.init(&loop, real_time = true)
	url := fmt.tprintf("http://127.0.0.1:%d/gzip/gzip-incompressible", server.port)
	err := fetch(&loop, {url = url}, keep_response, &resp, allocator)
	testing.expectf(t, err == .None, "fetch: %v", err)
	eventloop.set_timeout(&loop, stop, 1, &gate)
	eventloop.run(&loop)

	testing.expect(t, gate.reached, "the decode never reached a worker")
	testing.expectf(t, resp.status == -1, "the fetch finished before the loop was destroyed")
	eventloop.close_begin(&loop)
	testing.expectf(t, resp.error == .Cancelled, "want Cancelled from destroy, got %v", resp.error)
	sync.sema_post(&gate.release)
	eventloop.close_finish(&loop)
	response_destroy(&resp)
}

// An on_done that destroy runs may call fetch again, on the loop being destroyed: the
// fetch is refused with .Cancelled rather than started on a loop that will never run it,
// and nothing of it is left behind.
@(test)
fetch_from_an_on_done_run_by_destroy_is_refused :: proc(t: ^testing.T) {
	Refetch :: struct {
		loop:  ^eventloop.Loop,
		first: Response,
		again: Error,
		calls: int,
	}

	refetch :: proc(resp: Response, user_data: rawptr) {
		r := cast(^Refetch)user_data
		r.first = resp
		r.calls += 1
		r.again = fetch(r.loop, {url = "http://127.0.0.1:9/", timeout_ms = 1}, keep_response, nil)
	}

	loop: eventloop.Loop
	eventloop.init(&loop, real_time = true)
	r := Refetch {
		loop  = &loop,
		again = .None,
	}
	err := fetch(&loop, {url = "http://127.0.0.1:9/"}, refetch, &r)
	testing.expectf(t, err == .None, "fetch: %v", err)
	eventloop.destroy(&loop)
	testing.expectf(t, r.calls == 1 && r.first.error == .Cancelled, "on_done: %d calls, %v", r.calls, r.first.error)
	testing.expectf(t, r.again == .Cancelled, "a fetch from inside destroy: want Cancelled, got %v", r.again)
	response_destroy(&r.first)
}

// cancel ends a transfer wherever it is — before its first turn, and waiting on a server
// that never answers — with on_done run from inside cancel with .Cancelled, and the loop
// then has nothing left to wait for: a page's aborted fetch() (pkg/runtime/fetch.odin)
// must not hold the page open until the transfer's timeout.
@(test)
cancel_finishes_the_transfer_at_once :: proc(t: ^testing.T) {
	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	Cancel :: struct {
		handle:   Handle,
		resp:     Response,
		calls:    int,
		server:   ^Fixture_Server,
		before:   int,
		deadline: time.Time,
	}

	done :: proc(resp: Response, user_data: rawptr) {
		c := cast(^Cancel)user_data
		c.resp = resp
		c.calls += 1
	}

	cancel_when_stalled :: proc(loop: ^eventloop.Loop, user_data: rawptr) {
		c := cast(^Cancel)user_data

		if sync.atomic_load(&c.server.stalled) > c.before || time.since(c.deadline) > 0 {
			cancel(c.handle)
			return
		}

		eventloop.set_timeout(loop, cancel_when_stalled, 1, c)
	}

	for started in ([]bool{false, true}) {
		loop: eventloop.Loop
		eventloop.init(&loop, real_time = true)
		c := Cancel {
			server   = &server,
			before   = sync.atomic_load(&server.stalled),
			deadline = time.time_add(time.now(), 2 * time.Second),
		}
		url := fmt.tprintf("http://127.0.0.1:%d/stall/none", server.port)
		err := fetch(&loop, {url = url}, done, &c, handle = &c.handle)
		testing.expectf(t, err == .None && c.handle != nil, "fetch: %v", err)

		if started {
			// Once the request is out and the server is sitting on it.
			eventloop.set_timeout(&loop, cancel_when_stalled, 1, &c)
		} else {
			cancel(c.handle)
			testing.expectf(t, c.calls == 1, "not started: on_done ran %d times inside cancel", c.calls)
		}

		begin := time.tick_now()
		eventloop.run(&loop)
		took := time.tick_since(begin)
		testing.expectf(
			t,
			c.calls == 1 && c.resp.error == .Cancelled,
			"started=%v: on_done %d calls, %v",
			started,
			c.calls,
			c.resp.error,
		)
		testing.expectf(t, took < 5 * time.Second, "started=%v: the loop ran %v after the cancel", started, took)
		response_destroy(&c.resp)
		eventloop.destroy(&loop)
	}
}

// A redirect's Set-Cookie reaches the jar before the redirect is followed, so the next
// hop sends it, path-matched (x=1's path keeps it off /cookies/echo), HttpOnly included;
// a folded head stores the joined line. Without a jar nothing is sent, and a caller's
// own Cookie header wins over the jar's.
@(test)
a_redirect_sends_the_cookies_it_set :: proc(t: ^testing.T) {
	server: Fixture_Server

	if !fixture_server_start(t, &server) {
		return
	}

	defer fixture_server_stop(&server)

	s: net_session.Session
	net_session.init(&s)
	defer net_session.destroy(&s)

	cases := [?]struct {
		path:    string,
		session: ^net_session.Session,
		headers: []Header,
		want:    string,
	} {
		{"/cookies/echo", nil, nil, "-"},
		{"/cookies/set", &s, nil, "a=1; h=1"},
		{"/cookies/fold", &s, nil, "a=1; h=1; f=1"},
		{"/cookies/set", nil, nil, "-"},
		{"/cookies/echo", &s, {{"Cookie", "mine=1"}}, "mine=1"},
	}

	for c in cases {
		resp: Response
		loop: eventloop.Loop
		eventloop.init(&loop, real_time = true)
		url := fmt.tprintf("http://127.0.0.1:%d%s", server.port, c.path)
		err := fetch(&loop, {url = url, session = c.session, headers = c.headers}, keep_response, &resp)
		testing.expectf(t, err == .None, "%s: fetch: %v", c.path, err)
		eventloop.run(&loop)
		eventloop.destroy(&loop)
		testing.expectf(
			t,
			resp.error == .None && string(resp.body[:]) == c.want,
			"%s: want %q, got %v %q",
			c.path,
			c.want,
			resp.error,
			string(resp.body[:]),
		)
		response_destroy(&resp)
	}

	testing.expect_value(t, len(s.jar.cookies), 4)
}

@(private = "file")
keep_response :: proc(resp: Response, user_data: rawptr) {
	(cast(^Response)user_data)^ = resp
}

@(private = "file")
Busy_Pool_Gate :: struct {
	started:  int,
	release:  sync.Sema,
	released: bool,
}

@(private = "file")
busy_gate_work :: proc(user_data: rawptr) {
	gate := cast(^Busy_Pool_Gate)user_data
	sync.atomic_add(&gate.started, 1)
	sync.sema_wait(&gate.release)
}

@(private = "file")
busy_gate_arm :: proc(t: ^testing.T, loop: ^eventloop.Loop, gate: ^Busy_Pool_Gate) {
	for _ in 0 ..< eventloop.THREADPOOL_SIZE {
		testing.expect(t, eventloop.pool_submit(loop, busy_gate_work, nil, gate), "pool_submit")
	}

	deadline := time.tick_now()
	for sync.atomic_load(&gate.started) < eventloop.THREADPOOL_SIZE {
		if time.duration_seconds(time.tick_since(deadline)) > 2 {
			testing.fail_now(t, "worker pool did not park in time")
		}

		// A poll interval, not a wait for something: the condition is the atomic
		// `started` above, and 1 ms bounds how late it is seen.
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
busy_gate_release :: proc(gate: ^Busy_Pool_Gate) {
	if !sync.atomic_exchange(&gate.released, true) {
		for _ in 0 ..< eventloop.THREADPOOL_SIZE {
			sync.sema_post(&gate.release)
		}
	}
}

// BUSY_GATE_WATCHDOG is how long a test may run with the pool parked before the watchdog
// calls it a hang: far past the 200 ms timeouts the tests wait on, far short of a CI job's.
@(private = "file")
BUSY_GATE_WATCHDOG :: 10 * time.Second

// Busy_Gate_Watchdog guards a test whose Busy_Pool_Gate only on_done releases. Until the
// release every pool worker is parked, so the decode queued behind them never runs and
// eventloop.run never returns: a fetch whose on_done does not fire would hang the whole
// suite instead of failing its test. Past BUSY_GATE_WATCHDOG the watchdog thread releases
// the gate itself and records that it had to, which busy_gate_unwatch reports.
@(private = "file")
Busy_Gate_Watchdog :: struct {
	gate:  ^Busy_Pool_Gate,
	// Posted by busy_gate_unwatch once the run returned; the watchdog waits on it.
	done:  sync.Sema,
	fired: bool,
	th:    ^thread.Thread,
}

@(private = "file")
busy_gate_watch :: proc(w: ^Busy_Gate_Watchdog, gate: ^Busy_Pool_Gate) {
	w.gate = gate
	w.th = thread.create_and_start_with_poly_data(w, proc(w: ^Busy_Gate_Watchdog) {
		if sync.sema_wait_with_timeout(&w.done, BUSY_GATE_WATCHDOG) {
			return
		}

		// Already released is a slow run, not a hang: only an unreleased gate fires.
		if !sync.atomic_load(&w.gate.released) {
			sync.atomic_store(&w.fired, true)
			busy_gate_release(w.gate)
		}
	})
}

@(private = "file")
busy_gate_unwatch :: proc(t: ^testing.T, w: ^Busy_Gate_Watchdog, loc := #caller_location) {
	sync.sema_post(&w.done)
	thread.join(w.th)
	thread.destroy(w.th)
	testing.expectf(
		t,
		!sync.atomic_load(&w.fired),
		"on_done never released the busy pool: the watchdog did after %v",
		BUSY_GATE_WATCHDOG,
		loc = loc,
	)
}

@(private = "file")
Fixture_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	thread:   ^thread.Thread,
	stalled:  int,
}

@(private = "file")
fixture_server_start :: proc(t: ^testing.T, s: ^Fixture_Server) -> bool {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})

	if !testing.expectf(t, err == nil, "listen: %v", err) {
		return false
	}

	endpoint, _ := net.bound_endpoint(listener)
	s.listener = listener
	s.port = endpoint.port
	s.thread = thread.create_and_start_with_poly_data(s, serve_fixtures)
	return true
}

@(private = "file")
fixture_server_stop :: proc(s: ^Fixture_Server) {
	// Wakes the accept the server thread is blocked in.
	net.shutdown(s.listener, .Both)
	thread.join(s.thread)
	thread.destroy(s.thread)
	net.close(s.listener)
}

// serve_fixtures answers each connection on `s.listener` with the fixture its request
// target names, /<content-encoding>/<fixture>, until the listener is shut down.
@(private = "file")
serve_fixtures :: proc(s: ^Fixture_Server) {
	for {
		client, _, err := net.accept_tcp(s.listener)

		if err != nil {
			return
		}

		serve_one(s, client)
		net.close(client)
	}
}

@(private = "file")
serve_one :: proc(s: ^Fixture_Server, client: net.TCP_Socket) {
	request: [4096]byte
	n := 0
	for !strings.contains(string(request[:n]), "\r\n\r\n") {
		got, err := net.recv_tcp(client, request[n:])

		if err != nil || got == 0 || n + got == len(request) {
			return
		}

		n += got
	}

	// "GET /<encoding>/<name> HTTP/1.1"
	line := strings.truncate_to_byte(string(request[:n]), '\r')
	_, _, after_method := strings.partition(line, " /")
	target, _, _ := strings.partition(after_method, " ")
	encoding, _, name := strings.partition(target, "/")
	head: [256]byte

	if encoding == "stall" {
		sync.atomic_add(&s.stalled, 1)
		// Never answer: hold the connection until the client closes it, or for 2 s, so a
		// client that never closes fails its test rather than hanging the server's join.
		net.set_option(client, .Receive_Timeout, 2 * time.Second)
		for {
			got, err := net.recv_tcp(client, request[:])

			if err != nil || got == 0 {
				return
			}
		}
	}

	// /cookies/set and /cookies/fold answer 302 to /cookies/echo with Set-Cookie (the
	// second with an obs-fold line, which takes the transfer's folded-head path);
	// /cookies/echo answers the request's Cookie header, "-" without one.
	if encoding == "cookies" {
		response: string

		switch name {
		case "set":
			response = "HTTP/1.1 302 Found\r\nSet-Cookie: a=1\r\nLocation: /cookies/echo\r\nSet-Cookie: h=1; HttpOnly; Path=/cookies\r\nSet-Cookie: x=1; Path=/elsewhere\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
		case "fold":
			response = "HTTP/1.1 302 Found\r\nLocation: /cookies/echo\r\nSet-Cookie: f=1;\r\n Path=/cookies\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
		case:
			cookie := "-"
			lines := string(request[:n])
			for l in strings.split_iterator(&lines, "\r\n") {
				if strings.has_prefix(l, "Cookie: ") {
					cookie = l[len("Cookie: "):]
				}
			}

			response = fmt.bprintf(
				head[:],
				"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
				len(cookie),
				cookie,
			)
		}

		net.send_tcp(client, transmute([]byte)response)
		return
	}

	if encoding == "redirect" {
		body := find_in("gzip")
		response := fmt.bprintf(
			head[:],
			"HTTP/1.1 302 Found\r\nLocation: /%s\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
			name,
			len(body),
		)
		net.send_tcp(client, transmute([]byte)response)
		net.send_tcp(client, body)
		return
	}

	body := find_in(name)
	response := fmt.bprintf(
		head[:],
		"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Encoding: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
		encoding,
		len(body),
	)
	net.send_tcp(client, transmute([]byte)response)
	net.send_tcp(client, body)
}

// find_in returns `<name>.in` without allocating: the fixture server's thread runs in the
// default context, outside the test's tracking.
@(private = "file")
find_in :: proc(name: string) -> []byte {
	for f in fixtures {
		if strings.has_prefix(f.name, name) && f.name[len(name):] == ".in" {
			return f.data
		}
	}

	return nil
}

// Parking_Allocator forwards to `backing`, except that the first allocation of at least
// 16 KiB made on a thread other than `test_thread` sets `parked` and waits on `release`.
@(private = "file")
Parking_Allocator :: struct {
	backing:     runtime.Allocator,
	test_thread: int,
	deadline:    time.Time, // when the test's poll gives up on the worker
	parked:      bool, // atomic: a worker is waiting on `release`
	release:     sync.Sema,
	used:        bool,
	reached:     bool,
}

@(private = "file")
parking_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	gate := cast(^Parking_Allocator)allocator_data
	grows := mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed

	if grows && size >= 16 * 1024 && sync.current_thread_id() != gate.test_thread {
		if !sync.atomic_exchange(&gate.used, true) {
			sync.atomic_store(&gate.parked, true)
			sync.sema_wait(&gate.release)
		}
	}

	return gate.backing.procedure(gate.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
