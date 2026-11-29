#+build linux
package lava_runtime

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:time"
import html "lava:pkg/html"
import cookie "lava:pkg/http/cookie"
import proxy "lava:pkg/http/proxy"
import jsc "lava:pkg/jsc"
import eventloop "lava:pkg/runtime/eventloop"

// A crawl job is one HTML document run as a page on a dispatcher worker, waited on and
// captured: what the HTTP crawling adapter (`lava serve`, pkg/adapters, #15) asks of the
// engine for one request. The adapter fetched the document on its own thread; the page
// runs here as any runner page does — its own VM from the worker's pool, its own loop,
// its CPU budget, the runner's slicing — through a Page_Driver instead of a top-level
// script, so it is ticked beside the worker's other pages. Nothing of it reaches the
// adapter's thread but the job's outputs and the page's Result, both written before
// on_done.
//
// The wait order is #15's production order, cut to what this stage has:
//   load → network idle (when asked) → actions → selector wait → custom script → capture.
// `load` is the HTML loader's (page_html.odin). Without a network-idle wait it fires once
// the loop has idled after DOMContentLoaded — the page's script fetches are on that loop,
// so it waits for them — so a page whose loop never idles before then (a setInterval
// started at parse time) never reaches it and ends at its deadline: kept as it was,
// because callers of `wait=load` rely on timers and fetches the document starts while
// parsing having run by the capture. With a network-idle wait (#13), load fires at the
// first tick after DOMContentLoaded that finds nothing ready to run and no async or
// inserted script pending — as Chrome's does, those delay `load` — while timers due later
// and fetch/XHR requests still in flight do not hold it; the wait after it is what lets
// the page settle: it ends once no more than Crawl_Job.idle_inflight network requests
// (page_net.odin: fetch, XMLHttpRequest and `<script src>`) have been in flight for
// idle_ms, whatever timers keep running. The actions (page_crawl_actions.odin) run one at
// a time, the page settling after each: ticked until a tick finds nothing ready to run,
// and with a network-idle wait until the network is idle by the rule above. The fixed
// body wait and capture of network bodies are later work (#15). Cookies are the session's (Crawl_Job.cookie_jar):
// the adapter captures them from the jar it lent the page.

// Crawl_Outcome is how the driver ended a crawl job. `.None` means it did not: the
// page's Result says why (a limit kill, a cancel, a failed install or parse).
@(private = "file")
Crawl_Outcome :: enum {
	None,
	// Captured: Crawl_Job.body holds the document, or the script's result.
	Ok,
	// The job's deadline passed before the capture.
	Timeout,
	// The selector is not a valid selector list.
	Selector_Invalid,
	// The loop idled after `load` with no element matching the selector, so none can.
	Selector_Not_Found,
	// The custom script did not compile, rejected, threw, never settled with nothing left
	// to run, or resolved with a value JSON.stringify throws on. `message` says which.
	Script_Error,
	// The document could not be serialized.
	Failed,
	// An action failed: Crawl_Job.actions_result says which, `message` why.
	Action_Failed,
	// An action would navigate, which this stage does not follow.
	Action_Unsupported,
}

// Crawl_Job is one request's page: inputs the embedder sets before
// page_dispatcher_submit_crawl, outputs the worker writes before on_done. The embedder
// owns the struct and must keep it, and everything its inputs point to, alive until
// on_done has run; it reads the outputs only after on_done.
Crawl_Job :: struct {
	// The document, UTF-8 (html.decode_document's output).
	document:       []byte,
	// The document's URL: the page's origin (`location`) and its scripts' source name.
	url:            string,
	// The page actions, a JSON array the embedder validated (pkg/adapters'
	// actions_validate), run after the network-idle wait; "" for none.
	actions:        string,
	// A selector list to wait for after `load` and the actions; "" for none.
	selector:       string,
	// A custom script's body, run after the selector wait; "" for none. It runs as the
	// body of an async function with `_resolve`, `_reject`, `_delay(ms)` and
	// `_scrollBottom(maxScrolls, waitMs)` in scope (CRAWL_SCRIPT_HEAD), and
	// the job waits until it calls `_resolve` or `_reject` (#15's page script contract).
	script:         string,
	// Capture the value given to `_resolve`, JSON-serialized, instead of the document.
	script_result:  bool,
	// Wait for network idle after `load`: no more than idle_inflight requests in
	// flight for idle_ms (> 0) of wall time.
	network_idle:   bool,
	idle_ms:        int,
	idle_inflight:  int,
	// When the job times out, on the monotonic clock.
	deadline:       time.Tick,
	// The session's cookie jar the page's fetch(), XMLHttpRequest and document.cookie use
	// instead of the page's own (Runtime_State.cookie_jar), or nil for the page's own.
	// Borrowed until on_done; read and written on the worker thread while the embedder's
	// thread may use it too, which the jar's own mutex makes safe (pkg/http/cookie).
	cookie_jar:     ^cookie.Jar,
	// The proxy the page's own requests go through, the zero value for none. Its strings
	// are borrowed until on_done.
	proxy:          proxy.Proxy,
	// Owns `body`, `message` and `actions_result`. Used from the worker thread, so it
	// must be thread-safe.
	allocator:      runtime.Allocator,
	// Outputs.
	outcome:        Crawl_Outcome,
	body:           string,
	message:        string,
	// The actions' results, a JSON array of one entry per action that ran; "" when the
	// list did not end (no actions, a timeout or a kill before the last).
	actions_result: string,
	// The driver's own state.
	phase:          Crawl_Phase,
	actions_begun:  bool,
	script_begun:   bool,
	wake:           eventloop.Timer_ID,
	// When the network-idle wait began: the quiet window counts from here at the
	// earliest, so a page with no request yet still waits idle_ms for one to start.
	idle_since:     time.Tick,
	idle_wake:      eventloop.Timer_ID,
}

// Crawl_Phase is where the driver is in the wait order.
@(private = "file")
Crawl_Phase :: enum {
	Loading,
	Network_Idle,
	Actions,
	// Between two actions: the page settles before the next starts.
	Settle,
	Waiting,
	Script,
}

// CRAWL_SCRIPT_HEAD and CRAWL_SCRIPT_TAIL wrap a custom script: the script body (a JSON
// string literal between them) is compiled as an AsyncFunction taking `_resolve`,
// `_reject`, `_delay` and `_scrollBottom`, so a syntax error is a SyntaxError this wrapper catches rather
// than a failed evaluation with no message, and the body cannot close the wrapper's own
// brackets. The completion value is a probe the driver calls between ticks: undefined
// while the promise is pending, then "ok:<json>" or "error:<message>". A value
// JSON.stringify drops (undefined, a function) is reported as `null`.
//
// `_scrollBottom(maxScrolls = 30, waitMs = 50)` scrolls the viewport to the bottom of the
// document, waits, and repeats until document.scrollingElement.scrollHeight stops growing
// or maxScrolls scrolls were made; it resolves with the last height. The heights are
// internal/layout's estimate, which grows as the page appends content, so a page whose
// scroll listener or IntersectionObserver sentinel loads more is driven to its end.
//
// Deviates:
//   #15's wrapper is `new Promise(async (_resolve, _reject) => { … })`, whose throw is
//   lost (an async executor's rejection is nobody's); here a throw rejects the job.
//   `_clickElement` and `_sendKeys` are not defined yet. The result is
//   JSON, not a string the script must build. Pinned by pkg/adapters/serve_render_test.odin.
@(private = "file")
CRAWL_SCRIPT_HEAD :: `(() => {
  let state = 0, out = '';
  const settle = (s, v) => { if (state === 0) { state = s; out = v; } };
  const describe = (e) => { try { return String(e); } catch { return 'the script threw a value String() rejects'; } };
  try {
    const AsyncFunction = (async () => {}).constructor;
    const body = new AsyncFunction('_resolve', '_reject', '_delay', '_scrollBottom', `

@(private = "file")
CRAWL_SCRIPT_TAIL :: `);
    const _delay = (ms) => new Promise((r) => setTimeout(r, ms));
    const _scrollBottom = async (maxScrolls = 30, waitMs = 50) => {
      let last = -1;
      for (let i = 0; i < maxScrolls; i++) {
        const h = (document.scrollingElement || document.documentElement).scrollHeight;
        if (h === last) break;
        last = h;
        scrollTo(0, h);
        await _delay(waitMs);
      }
      return last;
    };
    new Promise((_resolve, _reject) => {
      body(_resolve, _reject, _delay, _scrollBottom).catch(_reject);
    }).then((v) => {
      let json;
      try { json = JSON.stringify(v); } catch (e) { settle(2, 'the result is not JSON-serializable: ' + describe(e)); return; }
      settle(1, json === undefined ? 'null' : json);
    }, (e) => settle(2, describe(e)));
  } catch (e) {
    settle(2, describe(e));
  }
  return () => state === 0 ? undefined : (state === 1 ? 'ok:' : 'error:') + out;
})()`

// page_dispatcher_submit_crawl hands `job` to the least-loaded worker of `d`, as a page
// the crawl driver runs (page_dispatcher_submit_driven).
//
// Params:
//   job     Borrowed until on_done; its inputs are read on the worker thread.
//   limits  As page_dispatcher_submit's: a CPU budget is required.
// Returns:
//   page_dispatcher_submit's contract: true when on_done will run exactly once for
//   `user_data`, by which time the job's outputs are written.
// Deviates:
//   n/a (no oracle): the adapter's own job, pinned by pkg/adapters/serve_*_test.odin.
page_dispatcher_submit_crawl :: proc(
	d: ^Page_Dispatcher,
	job: ^Crawl_Job,
	limits: Page_Limits,
	user_data: rawptr = nil,
) -> bool {
	driver := Page_Driver {
		start  = crawl_start,
		tick   = crawl_tick,
		data   = job,
		name   = job.url,
		origin = job.url,
	}
	return page_dispatcher_submit_driven(d, driver, limits, user_data)
}

// crawl_start parses and scripts the document up to DOMContentLoaded.
@(private = "file")
crawl_start :: proc(page: ^Page, data: rawptr) -> bool {
	job := cast(^Crawl_Job)data
	job.phase = .Loading

	if crawl_expired(job) {
		crawl_end(job, .Timeout, "the page timed out before it started")
		return false
	}

	if job.cookie_jar != nil {
		page.state.cookie_jar = job.cookie_jar
	}

	page.state.proxy = job.proxy

	// No document path: a `src` is never read from the server's disk. It is resolved
	// against the document's URL and fetched over the network on the page's loop
	// (page_script.odin), through the session's jar and proxy set above, which the
	// Loading phase ticks until it idles.
	return html_page_begin(page, job.document, job.url, "", job.url)
}

// crawl_tick is one round of the job: one page tick, then as many steps of the wait order
// as are ready.
@(private = "file")
crawl_tick :: proc(page: ^Page, data: rawptr) -> (alive: bool, did_work: bool) {
	job := cast(^Crawl_Job)data

	if crawl_expired(job) {
		message := "the page did not finish before its timeout"

		#partial switch job.phase {
		case .Network_Idle:
			message = "the page's network did not go idle before its timeout"
		case .Actions, .Settle:
			message = "the actions did not finish before the page's timeout"
		}

		crawl_end(job, .Timeout, message)
		return false, true
	}

	crawl_arm_wake(job, page)
	ticked: bool
	ticked, did_work = page_tick(page)

	if page.finished {
		return false, did_work
	}

	for {
		switch job.phase {
		case .Loading:
			// A tick that ran something may have left more for the next one. A
			// network-idle wait does not need the loop idle, only nothing ready now and
			// DOMContentLoaded behind it — a script still being fetched holds the
			// parse, and so `load` (see the header) — and no async or inserted script
			// still being fetched, which delays `load` as in Chrome.
			if ticked && (did_work || !job.network_idle || !crawl_content_loaded(page) || scripts_fetching(page)) {
				return true, did_work
			}

			if !html_page_fire_load(page) {
				return false, true
			}

			job.phase = .Network_Idle if job.network_idle else .Actions
			job.idle_since = time.tick_now()
			did_work = true
		case .Network_Idle:
			if !crawl_network_idle(job, page) {
				return true, did_work
			}

			job.phase = .Actions
		case .Actions:
			if job.actions == "" {
				job.phase = .Waiting
				continue
			}

			if !job.actions_begun {
				job.actions_begun = true
				did_work = true

				if !crawl_actions_begin(job, page) {
					return false, true
				}
			}

			reply, results, message := crawl_actions_step(job, page)

			if page.finished {
				delete(results, job.allocator)
				delete(message, job.allocator)
				return false, true
			}

			switch reply {
			case .Started:
				// A synchronous action is already done: ask again now rather than a
				// tick later.
				did_work = true
				continue
			case .Pending:
				if !crawl_loop_busy(page) {
					crawl_end(job, .Action_Failed, "an action never finished: the page has nothing left to run")
					return false, true
				}

				return true, did_work
			case .Step:
				// Settled from the next tick on, which runs after the action: this
				// round's ran before it.
				job.phase = .Settle
				job.idle_since = time.tick_now()
				return true, true
			case .Done:
				delete(message, job.allocator)
				job.actions_result = results
				job.phase = .Waiting
			case .Failed, .Unsupported:
				job.actions_result = results
				crawl_end(job, .Action_Failed if reply == .Failed else .Action_Unsupported, "")
				job.message = message
				return false, true
			}
		case .Settle:
			// The Loading phase's rule: a tick that ran something may have left more.
			if ticked && did_work {
				return true, did_work
			}

			if job.network_idle && !crawl_network_idle(job, page) {
				return true, did_work
			}

			job.phase = .Actions
		case .Waiting:
			if job.selector != "" {
				found, valid := crawl_selector_matches(page, job.selector)

				if !valid {
					crawl_end(job, .Selector_Invalid, "not a valid selector")
					return false, true
				}

				if !found {
					if !crawl_loop_busy(page) {
						crawl_end(
							job,
							.Selector_Not_Found,
							"no element matched the selector before the page went idle",
						)
						return false, true
					}

					return true, did_work
				}
			}

			job.phase = .Script
		case .Script:
			if job.script == "" {
				crawl_capture(job, page)
				return false, true
			}

			if !job.script_begun {
				job.script_begun = true
				did_work = true

				if !crawl_script_begin(job, page) {
					return false, true
				}
			}

			state, text := crawl_script_probe(job, page)

			if page.finished {
				delete(text, job.allocator)
				return false, true
			}

			switch state {
			case .Pending:
				if !crawl_loop_busy(page) {
					crawl_end(job, .Script_Error, "the script never settled: the page has nothing left to run")
					return false, true
				}

				return true, did_work
			case .Rejected:
				crawl_end(job, .Script_Error, "")
				job.message = text
				return false, true
			case .Resolved:
				if job.script_result {
					job.outcome = .Ok
					job.body = text
				} else {
					delete(text, job.allocator)
					crawl_capture(job, page)
				}

				return false, true
			}
		}
	}
}

// crawl_capture serializes the document into job.body.
@(private = "file")
crawl_capture :: proc(job: ^Crawl_Job, page: ^Page) {
	context.allocator = job.allocator
	job.body = html_page_view(page, .Serialize)

	if job.body == "" {
		crawl_end(job, .Failed, "the document could not be serialized")
		return
	}

	job.outcome = .Ok
}

@(private)
crawl_end :: proc(job: ^Crawl_Job, outcome: Crawl_Outcome, message: string) {
	job.outcome = outcome

	if message != "" {
		job.message = strings.clone(message, job.allocator)
	}
}

@(private = "file")
crawl_expired :: proc(job: ^Crawl_Job) -> bool {
	return time.tick_diff(time.tick_now(), job.deadline) <= 0
}

// crawl_loop_busy reports whether the page's loop still has something that keeps it
// alive: with nothing, no task can run that would change the document or settle a
// promise, so a wait for either can only end at the deadline — it ends now instead.
@(private)
crawl_loop_busy :: proc(page: ^Page) -> bool {
	loop := page.loop
	return loop != nil && eventloop.has_pending_work(loop) && !loop.backend_error && !loop.force_exit
}

// crawl_arm_wake keeps an unreffed timer on the page's loop due at the job's deadline, so
// a runner blocked on the page's descriptors wakes for it. Unreffed, so the loop still
// reads as idle with it armed; re-armed when page JS cleared it (clearTimeout takes any
// id), as page_run_until does with its own.
@(private = "file")
crawl_arm_wake :: proc(job: ^Crawl_Job, page: ^Page) {
	loop := page.loop

	if loop == nil || eventloop.timer_is_live(loop, job.wake) {
		return
	}

	left := time.duration_milliseconds(time.tick_diff(time.tick_now(), job.deadline))
	job.wake = eventloop.set_timeout(loop, crawl_wake, u64(max(left, 0)) + 1)
	eventloop.timer_unref(loop, job.wake)
}

@(private = "file")
crawl_content_loaded :: proc(page: ^Page) -> bool {
	if !page_dom_live(page) {
		return false
	}

	reached, ok := page.state.dom.reached.?
	return ok && reached >= .Content_Loaded
}

// crawl_network_idle reports whether the page's network has been quiet long enough: at
// most idle_inflight requests in flight, none begun or ended for idle_ms. A loop with
// nothing left to run can start no request, so it is idle at once. While the count is low
// enough it keeps an unreffed timer due when the window closes, as crawl_arm_wake does for
// the deadline, so a runner blocked on the page's descriptors wakes to see it.
@(private = "file")
crawl_network_idle :: proc(job: ^Crawl_Job, page: ^Page) -> bool {
	state := page.state

	if state == nil || !crawl_loop_busy(page) {
		return true
	}

	if state.net_inflight > job.idle_inflight {
		return false
	}

	last := job.idle_since

	if time.tick_diff(last, state.net_last_activity) > 0 {
		last = state.net_last_activity
	}

	left := time.Duration(job.idle_ms) * time.Millisecond - time.tick_since(last)

	if left <= 0 {
		return true
	}

	loop := page.loop

	if !eventloop.timer_is_live(loop, job.idle_wake) {
		job.idle_wake = eventloop.set_timeout(loop, crawl_wake, u64(time.duration_milliseconds(left)) + 1)
		eventloop.timer_unref(loop, job.idle_wake)
	}

	return false
}

// crawl_wake does nothing: firing is what ends a runner wait past the deadline.
@(private = "file")
crawl_wake :: proc(loop: ^eventloop.Loop, user_data: rawptr) {}

// crawl_selector_matches runs `css` against the document with the page's own selector
// engine — the one querySelector uses — natively, so no page JS runs for the check.
@(private = "file")
crawl_selector_matches :: proc(page: ^Page, css: string) -> (found: bool, valid: bool) {
	dom := page.state.dom
	sel, compiled := html.compile(&dom.selectors, css)

	if !compiled {
		return false, false
	}

	defer html.selector_destroy(&sel)
	node, searched := html.query_first(&dom.selectors, html.document(&dom.parser), sel)
	return searched && node != nil, true
}

// crawl_script_begin evaluates the wrapped script; its completion value, the probe, stays
// in page.eval_value (protected until page_close). Returns false when the job ended: the
// page was killed, or the wrapper itself failed to evaluate.
@(private = "file")
crawl_script_begin :: proc(job: ^Crawl_Job, page: ^Page) -> bool {
	literal, err := json.marshal(job.script, allocator = context.temp_allocator)

	if err != nil {
		crawl_end(job, .Script_Error, "the script could not be encoded")
		return false
	}

	source := strings.concatenate({CRAWL_SCRIPT_HEAD, string(literal), CRAWL_SCRIPT_TAIL}, context.temp_allocator)
	_, ok := page_eval(page, source, job.url)

	if page.finished {
		return false
	}

	if !ok {
		crawl_end(job, .Script_Error, "the script wrapper failed to evaluate")
		return false
	}

	return true
}

@(private = "file")
Probe_State :: enum {
	Pending,
	Resolved,
	Rejected,
}

// crawl_script_probe calls the probe; `text` (job.allocator) is the JSON result or the
// rejection's message.
@(private = "file")
crawl_script_probe :: proc(job: ^Crawl_Job, page: ^Page) -> (state: Probe_State, text: string) {
	if !crawl_probe_present(page) {
		return .Rejected, strings.clone("the script wrapper returned no probe", job.allocator)
	}

	raw, threw := crawl_probe_call(job, page)
	defer delete(raw, job.allocator)

	switch {
	case strings.has_prefix(raw, "ok:"):
		return .Resolved, strings.clone(raw[len("ok:"):], job.allocator)
	case strings.has_prefix(raw, "error:"):
		return .Rejected, strings.clone(raw[len("error:"):], job.allocator)
	case threw:
		return .Rejected, strings.clone("the script's probe threw", job.allocator)
	}

	return .Pending, ""
}

// crawl_probe_call calls the function page.eval_value holds — the custom script's probe
// or the actions' control function — with no arguments. `raw` (job.allocator) is what it
// returned when that was a string, "" otherwise; `threw` reports an exception, or no
// function to call. The call is page JS (a getter on a resolved value ran already, but
// the probe is still the page's function), so it is charged to the page's CPU budget.
@(private)
crawl_probe_call :: proc(job: ^Crawl_Job, page: ^Page) -> (raw: string, threw: bool) {
	if !crawl_probe_present(page) {
		return "", true
	}

	ctx := cast(jsc.JSContextRef)page.ctx
	text: string
	allocated: bool
	exception: jsc.JSValueRef
	vm_cpu_enter(page.vm)
	value := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)page.eval_value, nil, 0, nil, &exception)

	// Only a string is converted: it runs no page code, as converting an object would.
	if exception == nil && value != nil && jsc.JSValueIsString(ctx, value) {
		text, allocated = value_to_string(ctx, value)
	}

	vm_cpu_exit(page.vm)

	if ended, end := page_ended(page); ended {
		page_fail(page, end)
	}

	if allocated {
		raw = strings.clone(text, job.allocator)
		delete(text)
	}

	return raw, exception != nil
}

@(private = "file")
crawl_probe_present :: proc(page: ^Page) -> bool {
	return page.eval_value != nil && jsc.JSValueIsObject(cast(jsc.JSContextRef)page.ctx, page.eval_value)
}
