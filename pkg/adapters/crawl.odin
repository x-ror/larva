#+build linux
package larva_adapters

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:time"
import lava "lava:pkg/runtime"

// A crawl job is one HTML document run as a page on a dispatcher worker, waited on and
// captured: what `lava serve` (#15) asks of the engine for one request, and the order it
// asks in. What the engine can be asked is pkg/runtime's page_driver.odin; nothing here
// reaches past it. The server fetched the document on its own thread; the page
// runs here as any runner page does — its own VM from the worker's pool, its own loop,
// its CPU budget, the runner's slicing — through a lava.Page_Driver instead of a top-level
// script, so it is ticked beside the worker's other pages. Nothing of it reaches the
// adapter's thread but the job's outputs and the page's Result, both written before
// on_done.
//
// The wait order is #15's production order, cut to what this stage has:
//   load → network idle (when asked) → actions → selector wait → custom script → capture.
// `load` is the HTML loader's (lava.page_fire_load). Without a network-idle wait it fires once
// the loop has idled after DOMContentLoaded — the page's script fetches are on that loop,
// so it waits for them — so a page whose loop never idles before then (a setInterval
// started at parse time) never reaches it and ends at its deadline: kept as it was,
// because callers of `wait=load` rely on timers and fetches the document starts while
// parsing having run by the capture. With a network-idle wait (#13), load fires at the
// first tick after DOMContentLoaded that finds nothing ready to run and no async or
// inserted script pending — as Chrome's does, those delay `load` — while timers due later
// and fetch/XHR requests still in flight do not hold it; the wait after it is what lets
// the page settle: it ends once no more than Crawl_Config.idle_inflight network requests
// (lava.page_network_activity: fetch, XMLHttpRequest and `<script src>`) have been in flight for
// idle_ms, whatever timers keep running. The actions (crawl_actions.odin) run one at
// a time, the page settling after each: ticked until a tick finds nothing ready to run,
// and with a network-idle wait until the network is idle by the rule above. The fixed
// body wait and capture of network bodies are later work (#15). Cookies are the session's (Crawl_Config.network):
// the adapter captures them from the session it lent the page.

// Crawl_Outcome is how the driver ended a crawl job. `.None` means it did not: the
// page's Result says why (a limit kill, a cancel, a failed install or parse).
@(private)
Crawl_Outcome :: enum {
	None,
	// Captured: Crawl_Result.body holds the document, or the script's result.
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
	// An action failed: Crawl_Result.actions_result says which, `message` why.
	Action_Failed,
	// An action would navigate, which this stage does not follow.
	Action_Unsupported,
}

// Crawl_Config is what a job is asked to do, set before crawl_submit and not changed
// after. Everything it points to must stay valid until on_done.
@(private)
Crawl_Config :: struct {
	// The document, UTF-8 (html.decode_document's output).
	document:      []byte,
	// The document's URL: the page's origin (`location`) and its scripts' source name.
	url:           string,
	// The page actions, a JSON array actions_validate accepted, run after the
	// network-idle wait; "" for none.
	actions:       string,
	// A selector list to wait for after `load` and the actions; "" for none.
	selector:      string,
	// A custom script's body, run after the selector wait; "" for none. It runs as the
	// body of an async function with `_resolve`, `_reject`, `_delay(ms)` and
	// `_scrollBottom(maxScrolls, waitMs)` in scope (CRAWL_SCRIPT_HEAD), and
	// the job waits until it calls `_resolve` or `_reject` (#15's page script contract).
	script:        string,
	// Capture the value given to `_resolve`, JSON-serialized, instead of the document.
	script_result: bool,
	// Wait for network idle after `load`: no more than idle_inflight requests in
	// flight for idle_ms (> 0) of wall time.
	network_idle:  bool,
	idle_ms:       int,
	idle_inflight: int,
	// When the job times out, on the monotonic clock.
	deadline:      time.Tick,
	// The session the page belongs to and the request's own proxy when it is not the
	// session's. Used on the worker thread while the server's may use the session too,
	// which the session allows (pkg/session).
	network:       lava.Page_Network,
	// Owns the result's strings. Used from the worker thread, so it must be thread-safe.
	allocator:     runtime.Allocator,
}

// Crawl_Result is what the worker writes before on_done, and is read only after it.
@(private)
Crawl_Result :: struct {
	outcome:        Crawl_Outcome,
	body:           string,
	message:        string,
	// The actions' results, a JSON array of one entry per action that ran; "" when the
	// list did not end (no actions, a timeout or a kill before the last).
	actions_result: string,
}

// Crawl_State is the driver's own, the worker's alone.
@(private = "file")
Crawl_State :: struct {
	phase:         Crawl_Phase,
	actions_begun: bool,
	script_begun:  bool,
	wake:          lava.Page_Wake,
	// When the network-idle wait began: the quiet window counts from here at the
	// earliest, so a page with no request yet still waits idle_ms for one to start.
	idle_since:    time.Tick,
	idle_wake:     lava.Page_Wake,
}

// Crawl_Job is one request's page. Its owner keeps it alive until on_done has run.
@(private)
Crawl_Job :: struct {
	using config: Crawl_Config,
	result:       Crawl_Result,
	state:        Crawl_State,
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

// crawl_submit hands `job` to the least-loaded worker of `d`, as a page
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
@(private)
crawl_submit :: proc(
	d: ^lava.Page_Dispatcher,
	job: ^Crawl_Job,
	limits: lava.Page_Limits,
	user_data: rawptr = nil,
) -> bool {
	driver := lava.Page_Driver {
		start   = crawl_start,
		tick    = crawl_tick,
		data    = job,
		name    = job.url,
		origin  = job.url,
		network = job.network,
	}
	return lava.page_dispatcher_submit_driven(d, driver, limits, user_data)
}

// crawl_start parses and scripts the document up to DOMContentLoaded.
@(private = "file")
crawl_start :: proc(page: ^lava.Page, data: rawptr) -> bool {
	job := cast(^Crawl_Job)data
	job.state.phase = .Loading

	if crawl_expired(job) {
		crawl_end(job, .Timeout, "the page timed out before it started")
		return false
	}

	// A script's `src` is fetched on the page's loop, which the Loading phase ticks until
	// it idles.
	return lava.page_load_html(page, job.document, job.url)
}

// crawl_tick is one round of the job: one page tick, then as many steps of the wait order
// as are ready.
@(private = "file")
crawl_tick :: proc(page: ^lava.Page, data: rawptr) -> (alive: bool, did_work: bool) {
	job := cast(^Crawl_Job)data

	if crawl_expired(job) {
		message := "the page did not finish before its timeout"

		#partial switch job.state.phase {
		case .Network_Idle:
			message = "the page's network did not go idle before its timeout"
		case .Actions, .Settle:
			message = "the actions did not finish before the page's timeout"
		}

		crawl_end(job, .Timeout, message)
		return false, true
	}

	lava.page_keep_wake(page, &job.state.wake, time.tick_diff(time.tick_now(), job.deadline))
	ticked: bool
	ticked, did_work = lava.page_tick(page)

	if lava.page_is_finished(page) {
		return false, did_work
	}

	for {
		switch job.state.phase {
		case .Loading:
			// A tick that ran something may have left more for the next one. A
			// network-idle wait does not need the loop idle, only nothing ready now and
			// DOMContentLoaded behind it — a script still being fetched holds the
			// parse, and so `load` (see the header) — and no async or inserted script
			// still being fetched, which delays `load` as in Chrome.
			if ticked &&
			   (did_work ||
					   !job.network_idle ||
					   !lava.page_content_loaded(page) ||
					   lava.page_scripts_fetching(page)) {
				return true, did_work
			}

			if !lava.page_fire_load(page) {
				return false, true
			}

			job.state.phase = .Network_Idle if job.network_idle else .Actions
			job.state.idle_since = time.tick_now()
			did_work = true
		case .Network_Idle:
			if !crawl_network_idle(job, page) {
				return true, did_work
			}

			job.state.phase = .Actions
		case .Actions:
			if job.actions == "" {
				job.state.phase = .Waiting
				continue
			}

			if !job.state.actions_begun {
				job.state.actions_begun = true
				did_work = true

				if !crawl_actions_begin(job, page) {
					return false, true
				}
			}

			reply, results, message := crawl_actions_step(job, page)

			if lava.page_is_finished(page) {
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
				if !lava.page_loop_busy(page) {
					crawl_end(job, .Action_Failed, "an action never finished: the page has nothing left to run")
					return false, true
				}

				return true, did_work
			case .Step:
				// Settled from the next tick on, which runs after the action: this
				// round's ran before it.
				job.state.phase = .Settle
				job.state.idle_since = time.tick_now()
				return true, true
			case .Done:
				delete(message, job.allocator)
				job.result.actions_result = results
				job.state.phase = .Waiting
			case .Failed, .Unsupported:
				job.result.actions_result = results
				crawl_end(job, .Action_Failed if reply == .Failed else .Action_Unsupported, "")
				job.result.message = message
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

			job.state.phase = .Actions
		case .Waiting:
			if job.selector != "" {
				found, valid := lava.page_query_selector(page, job.selector)

				if !valid {
					crawl_end(job, .Selector_Invalid, "not a valid selector")
					return false, true
				}

				if !found {
					if !lava.page_loop_busy(page) {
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

			job.state.phase = .Script
		case .Script:
			if job.script == "" {
				crawl_capture(job, page)
				return false, true
			}

			if !job.state.script_begun {
				job.state.script_begun = true
				did_work = true

				if !crawl_script_begin(job, page) {
					return false, true
				}
			}

			state, text := crawl_script_probe(job, page)

			if lava.page_is_finished(page) {
				delete(text, job.allocator)
				return false, true
			}

			switch state {
			case .Pending:
				if !lava.page_loop_busy(page) {
					crawl_end(job, .Script_Error, "the script never settled: the page has nothing left to run")
					return false, true
				}

				return true, did_work
			case .Rejected:
				crawl_end(job, .Script_Error, "")
				job.result.message = text
				return false, true
			case .Resolved:
				if job.script_result {
					job.result.outcome = .Ok
					job.result.body = text
				} else {
					delete(text, job.allocator)
					crawl_capture(job, page)
				}

				return false, true
			}
		}
	}
}

// crawl_capture serializes the document into job.result.body. A document the page emptied
// is one like any other, "" and .Ok; .Failed, the contract's capture_failed, is only for
// one that could not be serialized.
@(private = "file")
crawl_capture :: proc(job: ^Crawl_Job, page: ^lava.Page) {
	markup, ok := lava.page_serialize_html(page, job.allocator)

	if !ok {
		crawl_end(job, .Failed, "the document could not be serialized")
		return
	}

	job.result.body = markup
	job.result.outcome = .Ok
}

@(private)
crawl_end :: proc(job: ^Crawl_Job, outcome: Crawl_Outcome, message: string) {
	job.result.outcome = outcome

	if message != "" {
		job.result.message = strings.clone(message, job.allocator)
	}
}

@(private = "file")
crawl_expired :: proc(job: ^Crawl_Job) -> bool {
	return time.tick_diff(time.tick_now(), job.deadline) <= 0
}

// crawl_network_idle reports whether the page's network has been quiet long enough: at
// most idle_inflight requests in flight, none begun or ended for idle_ms. A loop with
// nothing left to run can start no request, so it is idle at once. While the count is low
// enough it keeps a wake due when the window closes, so a runner blocked on the page's
// descriptors ticks to see it.
@(private = "file")
crawl_network_idle :: proc(job: ^Crawl_Job, page: ^lava.Page) -> bool {
	if !lava.page_loop_busy(page) {
		return true
	}

	inflight, activity := lava.page_network_activity(page)

	if inflight > job.idle_inflight {
		return false
	}

	last := job.state.idle_since

	if time.tick_diff(last, activity) > 0 {
		last = activity
	}

	left := time.Duration(job.idle_ms) * time.Millisecond - time.tick_since(last)

	if left <= 0 {
		return true
	}

	lava.page_keep_wake(page, &job.state.idle_wake, left)
	return false
}

// crawl_script_begin evaluates the wrapped script; its completion value, the probe, stays
// with the page for lava.page_call_eval_value. Returns false when the job ended: the
// page was killed, or the wrapper itself failed to evaluate.
@(private = "file")
crawl_script_begin :: proc(job: ^Crawl_Job, page: ^lava.Page) -> bool {
	literal, err := json.marshal(job.script, allocator = context.temp_allocator)

	if err != nil {
		crawl_end(job, .Script_Error, "the script could not be encoded")
		return false
	}

	source := strings.concatenate({CRAWL_SCRIPT_HEAD, string(literal), CRAWL_SCRIPT_TAIL}, context.temp_allocator)
	_, ok := lava.page_eval(page, source, job.url)

	if lava.page_is_finished(page) {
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
crawl_script_probe :: proc(job: ^Crawl_Job, page: ^lava.Page) -> (state: Probe_State, text: string) {
	raw, threw := lava.page_call_eval_value(page, job.allocator)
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
