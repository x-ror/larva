package lava_runtime

import "base:runtime"
import "core:strings"
import "core:time"
import eventloop "lava:pkg/eventloop"
import html "lava:pkg/html"
import jsc "lava:pkg/jsc"

// What an embedder drives an HTML page with: a Page_Driver and the steps its procs call
// on the page they are handed. A crawl request (pkg/adapters) is one; a CDP target (#16)
// would be another. The wait order, the wire format and the page scripts are the
// driver's; what it takes to know or do any of it on a live page is here, so a driver
// needs neither pkg/jsc nor a field of Page or Runtime_State.
//
// Every step runs on the page's thread, from inside the driver's procs, and says what it
// does on a page that has ended, since any step that runs page JS may end it: a driver
// asks page_is_finished after each, and answers "not alive" when it has.

// Page_Driver runs a page that is not one top-level script — an HTML document a
// crawl request loads, waits on and captures — beside the runner's script pages, under
// the same limits, slicing and VM pool. The runner creates the page
// (page_create: VM, context, Window globals) and then hands it to the driver.
//
// Both procs run on the runner's thread and may call page_tick, page_eval and the steps
// in this file on the page; neither may close it. `data` is the embedder's and must
// outlive the page's on_done; so must `name` and `origin`, which page_create reads.
Page_Driver :: struct {
	// start runs once, right after page_create, in page_runner_open_driven. Returns
	// whether the page goes on to be ticked; false ends it (its Result is page_close's:
	// a kill or a failure page_fail recorded, else .Ok).
	start:   proc(page: ^Page, data: rawptr) -> bool,
	// tick stands in for page_tick on every round: page_tick's contract — alive false
	// ends the page (page_close then decides the Result), did_work false lets the
	// runner block on the page's loop descriptor, bounded by its nearest timer.
	tick:    proc(page: ^Page, data: rawptr) -> (alive: bool, did_work: bool),
	data:    rawptr,
	// The page's source name (its inline scripts run under it) and origin (its
	// `location`), as page_create takes them.
	name:    string,
	origin:  string,
	// What page_create gives the page (Page_Network): borrowed until on_done.
	network: Page_Network,
}

// Page_Wake names a timer page_keep_wake armed; the zero value is none.
Page_Wake :: distinct eventloop.Timer_ID

// page_is_finished reports whether the page has ended — a limit, a failure — with its
// Result decided. Nothing more runs in it.
page_is_finished :: proc(page: ^Page) -> bool {
	return page.finished
}

// page_load_html starts the page on `document` (UTF-8): its DOM installed, the document
// parsed and its classic scripts run, up to and including DOMContentLoaded
// (html_page_begin, which says what a script fetched over the network does to that).
//
// Params:
//   url  The document's URL. A script's `src` is resolved against it and fetched through
//        the page's session; it is never read from this machine's disk.
// Returns:
//   false when the page has ended, its Result recorded.
page_load_html :: proc(page: ^Page, document: []byte, url: string) -> bool {
	return html_page_begin(page, document, url, "", url)
}

// page_fire_load is the page's `load` (html_page_fire_load): the scripts that have
// arrived, then `complete` and the window's `load`. When to call it is the driver's.
// Returns false when the page has ended.
page_fire_load :: proc(page: ^Page) -> bool {
	return html_page_fire_load(page)
}

// page_content_loaded reports whether DOMContentLoaded has fired; false on an ended page.
page_content_loaded :: proc(page: ^Page) -> bool {
	if !page_dom_live(page) {
		return false
	}

	reached, ok := page.state.dom.reached.?
	return ok && reached >= .Content_Loaded
}

// page_scripts_fetching reports whether a script that delays `load` is still being
// fetched (scripts_fetching); false on an ended page.
page_scripts_fetching :: proc(page: ^Page) -> bool {
	return scripts_fetching(page)
}

// page_loop_busy reports whether the page's loop still has something that keeps it
// alive: with nothing, no task can run that would change the document or settle a
// promise, so a wait for either can only end at its deadline.
page_loop_busy :: proc(page: ^Page) -> bool {
	loop := page.loop
	return loop != nil && eventloop.has_pending_work(loop) && !loop.backend_error && !loop.force_exit
}

// page_network_activity answers what a network-idle wait needs (page_net.odin).
//
// Returns:
//   inflight  Network requests the page began and has not ended.
//   last      When one last began or ended; the zero Tick for never.
page_network_activity :: proc(page: ^Page) -> (inflight: int, last: time.Tick) {
	if page.state == nil {
		return 0, {}
	}

	return page.state.net_inflight, page.state.net_last_activity
}

// page_keep_wake keeps a timer on the page's loop, due `after` from now when `wake` names
// none that is live, so that a runner blocked on the page's descriptors ticks the driver
// by then. A live one is left as it is. The timer does nothing, and is unreffed: the loop
// still reads as idle with it armed. Call it every tick — page JS can clear it
// (clearTimeout takes any id).
page_keep_wake :: proc(page: ^Page, wake: ^Page_Wake, after: time.Duration) {
	loop := page.loop

	if loop == nil || eventloop.timer_is_live(loop, eventloop.Timer_ID(wake^)) {
		return
	}

	id := eventloop.set_timeout(loop, page_wake_fired, u64(max(time.duration_milliseconds(after), 0)) + 1)
	eventloop.timer_unref(loop, id)
	wake^ = Page_Wake(id)
}

// page_query_selector runs a selector list against the document with the page's own
// selector engine — the one querySelector uses — natively, so no page JS runs for it.
//
// Returns:
//   matched  An element matches; false on an ended page.
//   valid    `css` is a selector list; meaningless (true) on an ended page.
page_query_selector :: proc(page: ^Page, css: string) -> (matched: bool, valid: bool) {
	if !page_dom_live(page) {
		return false, true
	}

	dom := page.state.dom
	sel, compiled := html.compile(&dom.selectors, css)

	if !compiled {
		return false, false
	}

	defer html.selector_destroy(&sel)
	node, searched := html.query_first(&dom.selectors, html.document(&dom.parser), sel)
	return searched && node != nil, true
}

// page_serialize_html is the document as it now is, allocated with `allocator`; ok false,
// and nothing allocated, when the page has ended or the document cannot be serialized.
page_serialize_html :: proc(page: ^Page, allocator := context.allocator) -> (out: string, ok: bool) {
	if !page_dom_live(page) {
		return "", false
	}

	return html.serialize(&page.state.dom.parser, allocator)
}

// page_call_eval_value calls the function the latest page_eval completed with, with no
// arguments: how a driver polls a script it started, between ticks.
//
// Returns:
//   text   What it returned when that was a string, allocated with `allocator`; "" for
//          anything else. Only a string is converted: that runs no page code, as
//          converting an object would.
//   threw  It threw, or page_eval completed with no function.
//
// The call is page JS — the function is the page's, whoever wrote its source — so it is
// one entry like page_eval's: charged to the page's CPU budget, its heap checked after,
// and a limit it hits ends the page.
page_call_eval_value :: proc(page: ^Page, allocator := context.allocator) -> (text: string, threw: bool) {
	ctx := cast(jsc.JSContextRef)page.ctx

	if page.finished || ctx == nil || page.eval_value == nil || !jsc.JSValueIsObject(ctx, page.eval_value) {
		return "", true
	}

	exception: jsc.JSValueRef
	vm_cpu_enter(page.vm)
	value := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)page.eval_value, nil, 0, nil, &exception)

	if exception == nil && value != nil && jsc.JSValueIsString(ctx, value) {
		raw, allocated := value_to_string(ctx, value)
		text = strings.clone(raw, allocator)

		if allocated {
			delete(raw)
		}
	}

	vm_cpu_exit(page.vm)
	// Once nothing unrooted is held: the check allocates, and can collect.
	page_heap_check(page)

	if ended, end := page_ended(page); ended {
		page_fail(page, end)
	}

	return text, exception != nil
}

// page_wake_fired does nothing: firing is what ends a runner's wait.
@(private = "file")
page_wake_fired :: proc(loop: ^eventloop.Loop, user_data: rawptr) {}
