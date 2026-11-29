package lava_runtime

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import http "lava:pkg/http"
import jsc "lava:pkg/jsc"

// Native backing for the WHATWG `fetch` and, through it, XMLHttpRequest. The JavaScript
// surface (Headers / Request / Response / Body, redirects, cookies per hop) lives in
// js/internal/fetch.js; this file provides the single `native.request` primitive it
// calls, which runs one exchange on pkg/http's transfer — the transport a page's
// document and `<script src>` already use. So every request a page makes presents the
// same TLS ClientHello, the same HTTP/2 preface (h2 when the server offers it) and the
// profile's header set for its destination (#8); before this, fetch() had a transport of
// its own that spoke HTTP/1.1 only, under a ClientHello that offered no h2, which a
// server could tell apart from the page's own document request.
//
// The promise is created in JS — fetch.js wraps native.request in `new Promise(...)`
// and passes the callbacks in — so the native side settles it by invoking exactly one
// of onResponse (then onChunk/onEnd for the body) or onError.
//
// pkg/http's transfer is Linux-only; on other targets http.fetch reports .No_Transport
// and every fetch() rejects, an honest "unsupported" rather than a silent success.

// Fetch_Request is one native.request in flight: the rooted JS callbacks and the
// pkg/http transfer. It lives from fetch_request_cb until the transfer's on_done
// (fetch_done), which frees it, so nothing else may hold it past that: the cancel
// handle JS keeps reads it through its private slot, which is cleared first.
//
// `allocator` is the owning Runtime_State's, captured at creation, because the struct is
// made inside a `proc "c"` (whose context is runtime.default_context) and freed from a
// loop callback that runs under the embedder's context (CLAUDE.md §4).
Fetch_Request :: struct {
	ctx:         jsc.JSContextRef,
	state:       ^Runtime_State,
	allocator:   runtime.Allocator,
	on_response: jsc.JSObjectRef, // GC-protected JS callback(head) — the promise resolves here
	on_error:    jsc.JSObjectRef, // GC-protected JS callback(message) — the promise rejects
	on_chunk:    jsc.JSObjectRef, // GC-protected JS callback(Uint8Array) — the body
	on_end:      jsc.JSObjectRef, // GC-protected JS callback(null) — the body is complete
	cancel_fn:   jsc.JSObjectRef, // GC-protected cancel handle (private data == this req)
	transfer:    http.Handle, // nil once on_done has run
	head_only:   bool, // a HEAD request: no body whatever the status
}

// What a page's fetch rejects with on any network failure: Chrome's text, which carries
// no detail either (the reason goes to DevTools, not the page).
@(private = "file")
FETCH_FAILED_MSG :: "Failed to fetch"

// The JSClass of the cancel handle, created once for the process: JSClassRef is
// context-group-independent, and sync.Once makes the lazy creation race-safe across
// the page runner's threads.
@(private = "file")
g_fetch_cancel_class: jsc.JSClassRef
@(private = "file")
g_fetch_cancel_once: sync.Once

@(private = "file")
fetch_init_cancel_class :: proc() {
	def := jsc.JSClassDefinition {
		class_name       = "FetchCancel",
		call_as_function = fetch_cancel_fn_cb,
	}
	g_fetch_cancel_class = jsc.JSClassCreate(&def)
}

// make_fetch_bindings builds the `native` object handed to js/internal/fetch.js.
make_fetch_bindings :: proc(ctx: jsc.JSContextRef) -> jsc.JSObjectRef {
	bindings := jsc.JSObjectMake(ctx, nil, nil)
	inject_native_function(ctx, bindings, "request", fetch_request_cb)
	return bindings
}

// fetch_request_cb is `native.request(method, url, headerLines, body, onResponse,
// onError, onChunk, onEnd, mode, initiator)`: one exchange of `url`, no redirect
// followed (fetch.js follows them per the request's redirect mode).
//
// Params:
//   headerLines  The Request's headers, pre-serialized "name: value\r\n" by fetch.js
//                (the page's cookies among them); names and values were validated when
//                they were set.
//   body         A Uint8Array, or null/undefined for none. A stream body was collected
//                by fetch.js first.
//   mode         The request's mode ("cors", "no-cors", "same-origin"): Sec-Fetch-Mode,
//                and with the initiator, whether Origin is sent.
//   initiator    The page's URL ("" for none), which Sec-Fetch-Site and Referer are
//                computed against.
// Returns:
//   { cancel }: calling cancel ends the exchange without invoking any callback (an abort,
//   or reader.cancel() on the body). undefined when fewer arguments came, after onError
//   for a request that cannot start.
// Node:
//   Chrome 158, tests/headers/chrome-158-linux.{h1,h2}.json "fetch-*" and "xhr", pinned by
//   pkg/http/request_headers_test.odin; a page's fetch to an h2-only origin goes over h2
//   (scripts/run-page-fetch-h2-smoke.mjs, `make test-page-fetch-h2-smoke`).
// Deviates:
//   The body is buffered, not streamed: pkg/http reads the whole response (up to its
//   64 MiB cap) before onResponse runs, which then delivers it as one chunk, so a page
//   sees the head only once the body is complete, and a response that never ends is cut
//   by pkg/http's 30 s transfer timeout. A request body stream is likewise collected
//   before the request starts (fetch.js), where Chrome streams it over h2. Both trade
//   streaming for one transport; pinned by the web cases' unchanged output.
fetch_request_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count < 8 {
		return jsc.JSValueMakeUndefined(ctx)
	}

	on_response := callback_arg(ctx, arguments[4])
	on_error := callback_arg(ctx, arguments[5])
	on_chunk := callback_arg(ctx, arguments[6])
	on_end := callback_arg(ctx, arguments[7])

	if on_response == nil || on_error == nil || on_chunk == nil || on_end == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	state := get_state_from_ctx(ctx)
	loop := get_loop_from_ctx(ctx)

	if state == nil || loop == nil {
		fetch_reject_now(ctx, on_error)
		return jsc.JSValueMakeUndefined(ctx)
	}

	method, method_alloc := jsc_value_to_string_or_default(ctx, arguments[0])
	defer if method_alloc {
		delete(method)
	}
	url, url_alloc := jsc_value_to_string_or_default(ctx, arguments[1])
	defer if url_alloc {
		delete(url)
	}
	header_lines, header_alloc := jsc_value_to_string_or_default(ctx, arguments[2])
	defer if header_alloc {
		delete(header_lines)
	}
	mode_text, initiator: string
	mode_alloc, initiator_alloc: bool

	if argument_count >= 10 {
		mode_text, mode_alloc = jsc_value_to_string_or_default(ctx, arguments[8])
		initiator, initiator_alloc = jsc_value_to_string_or_default(ctx, arguments[9])
	}

	defer if mode_alloc {
		delete(mode_text)
	}
	defer if initiator_alloc {
		delete(initiator)
	}

	// Views into the JSC-borrowed buffer, valid for this call: http.fetch copies all of
	// the request before it returns.
	body, _ := typed_array_view(ctx, arguments[3])
	req := http.Request {
		method      = method,
		url         = url,
		headers     = fetch_parse_header_lines(header_lines),
		body        = body,
		session        = state.session,
		own_cookies    = true, // fetch.js sends and stores the page's cookies itself, per credentials mode
		proxy_override = state.proxy_override,
		destination = .Empty,
		mode        = fetch_mode(mode_text),
		initiator   = initiator,
		redirect    = .Manual,
	}

	f := new(Fetch_Request, state.allocator)
	f^ = {
		ctx       = ctx,
		state     = state,
		allocator = state.allocator,
		head_only = method == "HEAD",
	}
	// The heap for the transfer, as page_script.odin's fetches use: pkg/http may decode a
	// body on a pool worker and free through the allocator after the loop is gone
	// (http.fetch's contract), and fetch_done hands the body's buffer to JSC, whose
	// deallocator frees on the heap.
	err := http.fetch(loop, req, fetch_done, f, runtime.heap_allocator(), &f.transfer)

	if err != .None {
		free(f, state.allocator)
		fetch_reject_now(ctx, on_error)
		return jsc.JSValueMakeUndefined(ctx)
	}

	js_root_set(ctx, &f.on_response, on_response)
	js_root_set(ctx, &f.on_error, on_error)
	js_root_set(ctx, &f.on_chunk, on_chunk)
	js_root_set(ctx, &f.on_end, on_end)
	js_root_set(ctx, &f.cancel_fn, jsc.JSObjectMake(ctx, g_cancel_class(), f))
	fetch_track_active(state, f)

	controls := jsc.JSObjectMake(ctx, nil, nil)
	set_named(ctx, controls, "cancel", cast(jsc.JSValueRef)f.cancel_fn)
	return cast(jsc.JSValueRef)controls
}

// fetch_done is the transfer's on_done, on the loop thread: it settles the JS side — the
// head through onResponse, then the body as one chunk and onEnd, or onError — and frees
// the request. A .Cancelled outcome (cancel, the page's teardown, the loop's) invokes
// nothing: an abort's JS side has already settled, and a page being torn down runs no
// more JS.
@(private = "file")
fetch_done :: proc(response: http.Response, user_data: rawptr) {
	f := cast(^Fetch_Request)user_data
	resp := response
	defer http.response_destroy(&resp)
	f.transfer = nil
	// Untracked before the callbacks, so a fetch they start is the page's only one in
	// flight; the count never reads idle in between, since page_net_end and that fetch's
	// page_net_begin run in the same turn.
	fetch_untrack_active(f.state, f)

	switch {
	case resp.error == .Cancelled:
	case resp.error != .None:
		fetch_invoke(f, f.on_error, js_string_value(f.ctx, FETCH_FAILED_MSG))
	case:
		fetch_deliver(f, &resp)
	}

	fetch_release(f)
}

// fetch_deliver hands a complete response to JS: onResponse({status, statusText,
// headers, hasBody}), then, for a response that may carry a body, onChunk with its bytes
// (when there are any) and onEnd(null). The body's buffer is the transfer's, from the
// heap, handed to JSC without a copy.
@(private = "file")
fetch_deliver :: proc(f: ^Fetch_Request, resp: ^http.Response) {
	has_body := !fetch_status_has_no_body(f.head_only, resp.status)
	names := make([]string, 2 * len(resp.headers), context.temp_allocator)
	for &h, i in resp.headers {
		names[2 * i], names[2 * i + 1] = h.name, h.value
	}

	head := jsc.JSObjectMake(f.ctx, nil, nil)
	set_named(f.ctx, head, "status", jsc.JSValueMakeNumber(f.ctx, f64(resp.status)))
	set_named(f.ctx, head, "statusText", js_string_value(f.ctx, resp.reason))
	set_named(f.ctx, head, "headers", cast(jsc.JSValueRef)build_string_array(f.ctx, names))
	set_named(f.ctx, head, "hasBody", jsc.JSValueMakeBoolean(f.ctx, b32(has_body)))

	// Each step may run page JS that cancels: the handle's private is still this
	// request, and cancel sees transfer == nil and does nothing, so the steps go on.
	fetch_invoke(f, f.on_response, cast(jsc.JSValueRef)head)

	if !has_body {
		return
	}

	if len(resp.body) > 0 {
		bytes := resp.body[:]
		resp.body = {}
		fetch_invoke(f, f.on_chunk, make_uint8_array(f.ctx, bytes))
	}

	fetch_invoke(f, f.on_end, jsc.JSValueMakeNull(f.ctx))
}

// fetch_invoke calls one of the request's callbacks with `arg`; an exception is the
// page's uncaught error.
@(private = "file")
fetch_invoke :: proc(f: ^Fetch_Request, fn: jsc.JSObjectRef, arg: jsc.JSValueRef) {
	arg := arg
	exception: jsc.JSValueRef
	invoke_user_callback(f.ctx, fn, &arg, 1, &exception)

	if exception != nil && !report_uncaught(f.ctx, exception) {
		mark_async_failed(f.ctx)
	}
}

// fetch_release drops the request's GC roots and frees it. The cancel handle outlives
// it in JS (Response.body keeps it for reader.cancel()), so its private back-pointer is
// cleared before the root goes: a later cancel() reads nil and does nothing.
@(private = "file")
fetch_release :: proc(f: ^Fetch_Request) {
	js_root_clear(f.ctx, &f.on_response)
	js_root_clear(f.ctx, &f.on_error)
	js_root_clear(f.ctx, &f.on_chunk)
	js_root_clear(f.ctx, &f.on_end)
	js_root_clear_private(f.ctx, &f.cancel_fn)
	free(f, f.allocator)
}

// fetch_cancel_fn_cb is the handle's call: it ends a transfer still in flight, whose
// on_done (fetch_done) then runs from inside http.cancel with .Cancelled, releasing the
// request without invoking any callback. The JS caller rejects the promise or errors
// the body stream itself.
@(private = "file")
fetch_cancel_fn_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	f := cast(^Fetch_Request)jsc.JSObjectGetPrivate(function)

	if f != nil && f.transfer != nil {
		http.cancel(f.transfer)
	}

	return jsc.JSValueMakeUndefined(ctx)
}

@(private = "file")
g_cancel_class :: proc() -> jsc.JSClassRef {
	sync.once_do(&g_fetch_cancel_once, fetch_init_cancel_class)
	return g_fetch_cancel_class
}

// fetch_parse_header_lines splits fetch.js's "name: value\r\n" block into headers, views
// into `lines`, in the temp arena.
@(private = "file")
fetch_parse_header_lines :: proc(lines: string) -> []http.Header {
	out := make([dynamic]http.Header, 0, strings.count(lines, "\r\n"), context.temp_allocator)
	rest := lines
	for line in strings.split_iterator(&rest, "\r\n") {
		name, sep, value := strings.partition(line, ": ")

		if sep != "" {
			append(&out, http.Header{name, value})
		}
	}

	return out[:]
}

// fetch_mode maps a Request's mode onto pkg/http's; anything unknown is cors, the
// default a Request is constructed with.
@(private = "file")
fetch_mode :: proc(mode: string) -> http.Mode {
	switch mode {
	case "no-cors":
		return .No_Cors
	case "same-origin":
		return .Same_Origin
	case "navigate":
		return .Navigate
	}

	return .Cors
}

// fetch_status_has_no_body mirrors the rule that 1xx, 204, 205, 304 and any response to
// HEAD carry no message body: the Response gets a null body.
@(private = "file")
fetch_status_has_no_body :: proc(head_only: bool, status: int) -> bool {
	if head_only {
		return true
	}

	switch status {
	case 101, 103, 204, 205, 304:
		return true
	}

	return false
}

// fetch_reject_now rejects before a request exists (no page state or loop, a request
// pkg/http refuses).
@(private = "file")
fetch_reject_now :: proc(ctx: jsc.JSContextRef, on_error: jsc.JSObjectRef) {
	arg := js_string_value(ctx, FETCH_FAILED_MSG)
	exception: jsc.JSValueRef
	jsc.JSObjectCallAsFunction(ctx, on_error, nil, 1, &arg, &exception)
}

// fetch_track_active / fetch_untrack_active keep the page's in-flight set: what
// fetch_shutdown_active cancels at teardown, and the network-idle count (page_net.odin),
// one begin and one end per request.
@(private = "file")
fetch_track_active :: proc(state: ^Runtime_State, f: ^Fetch_Request) {
	append(&state.active_fetches, f)
	page_net_begin(state)
}

@(private = "file")
fetch_untrack_active :: proc(state: ^Runtime_State, f: ^Fetch_Request) {
	for i in 0 ..< len(state.active_fetches) {
		if state.active_fetches[i] == f {
			// An unordered bag (membership only), so swap-remove in O(1).
			unordered_remove(&state.active_fetches, i)
			page_net_end(state)
			return
		}
	}
}

// fetch_shutdown_active cancels every request in flight without invoking its callbacks,
// while the context is still alive: before the loop closes (page_close) and from
// destroy_runtime_state. Each cancel runs that request's fetch_done, which untracks and
// frees it, so the loop ends; a second call finds the set empty.
fetch_shutdown_active :: proc(state: ^Runtime_State) {
	if state == nil {
		return
	}

	for len(state.active_fetches) > 0 {
		f := state.active_fetches[0]

		if f.transfer == nil {
			// Not reachable: fetch_done clears the transfer and untracks together. But a
			// request without a transfer must not spin this loop.
			fetch_untrack_active(state, f)
			continue
		}

		http.cancel(f.transfer)
	}
}
