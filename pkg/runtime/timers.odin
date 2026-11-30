package lava_runtime

import "base:runtime"
import "core:c"
import eventloop "lava:pkg/eventloop"
import jsc "lava:pkg/jsc"

// JS_Callback bridges a JS function into an event-loop Callback. The function
// and any trailing timer arguments are GC-protected for the lifetime of the
// binding so JavaScriptCore cannot collect them between scheduling and firing.
JS_Callback :: struct {
	ctx:       jsc.JSContextRef,
	func:      jsc.JSObjectRef,
	// Trailing arguments forwarded to the callback on every fire
	// (setTimeout/Interval(fn, delay, ...args), setImmediate(fn, ...args)).
	// Owned + GC-protected by this binding; nil when there are none.
	args:      []jsc.JSValueRef,
	repeating: bool,
	// allocator made this binding and its args slice, and is the only one that may
	// free them: the owning Runtime_State's, captured by the timer native that made
	// the binding — the same capture fetch makes for its requests (CLAUDE.md §4).
	// The native is a `proc "c"`, so its ambient allocator is
	// runtime.default_context()'s heap, while the free runs under a different
	// context depending on the path: eval's, when the loop fires, re-arms or tears
	// the binding down; the heap again, when clearTimeout/clearImmediate disposes it
	// synchronously inside clear_timer_cb (eventloop.clear_timeout runs the dispose
	// eagerly). Neither side may trust the ambient allocator, so the binding carries
	// its own, and free_js_callback depends on nothing but the binding. Taking the
	// state's allocator rather than a hard-coded heap keeps bindings visible to the
	// embedder's allocator, so a leaked binding shows up in a tracking test instead
	// of vanishing into malloc. Pinned by pkg/runtime/timer_binding_alloc_test.odin.
	allocator: runtime.Allocator,
}

@(private = "file")
make_js_callback :: proc(
	ctx: jsc.JSContextRef,
	fn: jsc.JSObjectRef,
	repeating: bool,
	args: []jsc.JSValueRef,
	allocator: runtime.Allocator,
) -> ^JS_Callback {
	jsc.JSValueProtect(ctx, cast(jsc.JSValueRef)fn)
	cb := new(JS_Callback, allocator)
	cb.ctx = ctx
	cb.allocator = allocator
	cb.func = fn
	cb.args = args
	cb.repeating = repeating
	return cb
}

// capture_timer_args clones and GC-protects the trailing timer arguments — every
// argument at or after `start` (index 2 for setTimeout/setInterval, 1 for
// setImmediate). The returned slice is owned by the JS_Callback and released by
// free_js_callback. Returns nil when there are none (or on allocation failure).
// `allocator` must be the one the owning JS_Callback is made with.
@(private = "file")
capture_timer_args :: proc(
	ctx: jsc.JSContextRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	start: int,
	allocator: runtime.Allocator,
) -> []jsc.JSValueRef {
	n := int(argument_count) - start

	if n <= 0 {
		return nil
	}

	args, err := make([]jsc.JSValueRef, n, allocator)

	if err != nil {
		return nil
	}

	for i in 0 ..< n {
		v := arguments[start + i]
		jsc.JSValueProtect(ctx, v)
		args[i] = v
	}
	return args
}

// free_js_callback releases a binding. When release_roots is true it also
// unprotects the function and every forwarded argument; when false, only the
// native binding memory is released and the roots stay with the process-lifetime
// VM. Called once per binding - by js_callback_trampoline on a one-shot's only
// fire, or by js_callback_dispose when the loop drops the binding without
// (re-)firing.
@(private = "file")
free_js_callback :: proc(cb: ^JS_Callback, release_roots := true) {
	if release_roots {
		jsc.JSValueUnprotect(cb.ctx, cast(jsc.JSValueRef)cb.func)
		for arg in cb.args {
			jsc.JSValueUnprotect(cb.ctx, arg)
		}
	}

	allocator := cb.allocator
	delete(cb.args, allocator)
	free(cb, allocator)
}

// should_release_fired_callback_roots keeps normal callback GC-root cleanup on
// every platform except the Windows one-shot CLI exit edge. A heavy final JS
// callback (crypto.scrypt's setImmediate-backed ROMix is the current canary, but
// the same holds for any timer/immediate/I-O callback) can leave JSC worker
// threads alive; unprotecting the just-fired callback root as the last loop work
// then poisons Windows process teardown and ExitProcess reports 127. If more loop
// work exists, keep releasing roots so long-running scripts do not leak every
// one-shot timer/immediate callback. The VM is already intentionally leaked on
// Windows at eval exit, so the final callback root is reclaimed by the OS with the
// rest of the process.
//
// "Last loop work" is has_pending_work() read from inside the trampoline: run_once
// uncounts the firing task (immediates/I-O/close removed before the call, one-shot
// timers ref-dropped at pop) before invoking it, so the check sees only the work
// queued *behind* this callback — true for any final callback, not just setImmediate.
@(private = "file")
should_release_fired_callback_roots :: proc(loop: ^eventloop.Loop) -> bool {
	when ODIN_OS == .Windows {
		return eventloop.has_pending_work(loop)
	}
	return true
}

@(private = "file")
js_callback_trampoline :: proc(loop: ^eventloop.Loop, user_data: rawptr) {
	cb := cast(^JS_Callback)user_data

	if cb == nil {
		return
	}

	exception: jsc.JSValueRef
	invoke_user_callback(cb.ctx, cb.func, raw_data(cb.args), c.size_t(len(cb.args)), &exception)

	if exception != nil && !report_uncaught(cb.ctx, exception) {
		mark_async_failed(cb.ctx)
	}

	// Non-repeating callbacks (setTimeout/setImmediate/microtasks) fire once;
	// release their GC protection and heap binding. Repeating timers keep the
	// binding alive for the next tick — it is released by js_callback_dispose
	// (the loop's dispose hook) when the interval is cleared, since the
	// trampoline never runs for a cancelled timer.
	if !cb.repeating {
		free_js_callback(cb, should_release_fired_callback_roots(loop))
	}
}

// js_callback_dispose is the event loop's dispose hook for timer/immediate
// bindings: it releases a JS_Callback the loop drops without firing (a cleared
// setTimeout/setImmediate) or after firing without re-arming (a setInterval
// cleared from within its own callback). It mirrors the trampoline's one-shot
// cleanup, so a binding is freed exactly once — by the trampoline when it fires
// for the last time, or here when it is cancelled.
@(private = "file")
js_callback_dispose :: proc(user_data: rawptr) {
	cb := cast(^JS_Callback)user_data

	if cb == nil {
		return
	}

	free_js_callback(cb)
}

// timer_delay_ms reads setTimeout/setInterval's `timeout` argument as Chrome's binding
// does, on both surfaces: a WebIDL `long`, then a negative value is 0.
//
// Params:
//   op  The method, for the prefix of a conversion TypeError.
// Returns:
//   The delay in ms, in [0, 2^31 - 1]; ok false when the conversion threw, the error
//   in `exception` — the caller then schedules nothing.
// Node:
//   No counterpart; Chrome is the oracle. ToNumber runs the argument's valueOf/toString
//   (once, at the call) and its error propagates; a BigInt or a Symbol throws a
//   TypeError. Then truncation modulo 2^32 read as signed: NaN, ±Infinity, -1, 2^31 and
//   2^32 - 1 are 0 ms, 2^32 + 5 is 5 ms, 4.9 is 4 ms. A 0 ms delay stays 0 — node's
//   floor of 1 ms is gone — so it is queued as a task at once
//   (eventloop.set_timer). Recorded on Chrome 158.0.8127.88:
//   tests/web/cases/timers-delay-coercion.
//
// The nesting clamp (4 ms past level 5) is the loop's, which knows the running task.
// Out of the u64() conversion's way: webidl_long's result is an exact integer in
// [-2^31, 2^31 - 1], never NaN or out of range.
@(private = "file")
timer_delay_ms :: proc(
	ctx: jsc.JSContextRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	op: string,
	exception: ^jsc.JSValueRef,
) -> (
	u64,
	bool,
) {
	// An omitted timeout is the IDL default, 0.
	if argument_count < 2 {
		return 0, true
	}

	n, ok := web_to_number(ctx, arguments[1], op, exception)

	if !ok {
		return 0, false
	}

	x := webidl_long(n)
	return x > 0 ? u64(x) : 0, true
}

set_timeout_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	// One state lookup serves both the loop and the binding allocator (see
	// JS_Callback.allocator); get_loop_from_ctx would repeat the two FFI crossings.
	// The handler is required: Chrome's binding throws its arity TypeError, no `code`
	// ("Failed to execute 'setTimeout' on 'Window': 1 argument required, but only 0 present.",
	// Chrome 158, tests/web/cases/timers-errors). Before the state lookup, so a context
	// without a loop answers the same.
	if argument_count < 1 {
		web_throw_type_error(ctx, "setTimeout", "1 argument required, but only 0 present.", exception)
		return nil
	}

	state := get_state_from_ctx(ctx)

	if state == nil || state.loop == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	loop, alloc := state.loop, state.allocator

	fn := callback_arg(ctx, arguments[0])

	if fn == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	// Converted before anything is captured: a throwing conversion schedules nothing.
	delay, ok := timer_delay_ms(ctx, argument_count, arguments, "setTimeout", exception)

	if !ok {
		return nil
	}

	// Trailing args (setTimeout(fn, delay, ...args)) are forwarded on fire.
	cb := make_js_callback(ctx, fn, false, capture_timer_args(ctx, argument_count, arguments, 2, alloc), alloc)
	id := eventloop.set_timeout(loop, js_callback_trampoline, delay, cb, js_callback_dispose)
	return jsc.JSValueMakeNumber(ctx, f64(id))
}

set_interval_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	// One state lookup serves both the loop and the binding allocator (see
	// JS_Callback.allocator); get_loop_from_ctx would repeat the two FFI crossings.
	// The handler is required: Chrome's binding throws its arity TypeError, no `code`
	// ("Failed to execute 'setInterval' on 'Window': 1 argument required, but only 0 present.",
	// Chrome 158, tests/web/cases/timers-errors). Before the state lookup, so a context
	// without a loop answers the same.
	if argument_count < 1 {
		web_throw_type_error(ctx, "setInterval", "1 argument required, but only 0 present.", exception)
		return nil
	}

	state := get_state_from_ctx(ctx)

	if state == nil || state.loop == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	loop, alloc := state.loop, state.allocator

	fn := callback_arg(ctx, arguments[0])

	if fn == nil {
		return jsc.JSValueMakeUndefined(ctx)
	}

	// Converted before anything is captured: a throwing conversion schedules nothing.
	interval, ok := timer_delay_ms(ctx, argument_count, arguments, "setInterval", exception)

	if !ok {
		return nil
	}

	// Trailing args (setInterval(fn, delay, ...args)) are forwarded on every fire.
	cb := make_js_callback(ctx, fn, true, capture_timer_args(ctx, argument_count, arguments, 2, alloc), alloc)
	id := eventloop.set_interval(loop, js_callback_trampoline, interval, cb, js_callback_dispose)
	return jsc.JSValueMakeNumber(ctx, f64(id))
}

// clear_timeout_web_cb and clear_interval_web_cb are clearTimeout and clearInterval: they
// cancel the timer `id` if, and only if, the JS timer globals created it, reading the id
// as Chrome does.
//
// Node:
//   No counterpart; Chrome is the oracle. The id is a WebIDL `long`: ToNumber, then
//   truncation and modulo 2^32, so "N.0", " N", "0xN", N + 0.5, N ± 2^32, N + 2^33,
//   [N] and new String("N") all cancel timer N, and a result ≤ 0 is a no-op. A
//   conversion that fails throws a TypeError, no `code`, with the binding's prefix:
//   "Failed to execute 'clearTimeout' on 'Window': Cannot convert a BigInt value to a
//   number" (also for a BigInt wrapper), "… a Symbol value …", "… Cannot convert object
//   to primitive value". An error the argument's own valueOf/toString/toPrimitive
//   throws propagates unchanged. Recorded on Chrome 158.0.8127.88; pinned by
//   tests/web/cases/timers-clear-id-forms.
// Deviates:
//   A Lava id of 2^31 or more cannot be cleared, since a `long` cannot name it; Chrome's
//   ids are `long`s and never get there, and a loop issuing two billion handles is not a
//   page we keep alive. Pinned by js_clear_globals_on_web_cannot_name_an_id_past_2_31.
//   A non-callable Symbol.toPrimitive throws with the prefix but not V8's rendering of
//   the value and object ("'1' returned for property … of object '#<Object>' is not a
//   function"); the case pins the prefix only.
clear_timeout_web_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	return clear_timer_web(ctx, argument_count, arguments, exception, "clearTimeout")
}

clear_interval_web_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	return clear_timer_web(ctx, argument_count, arguments, exception, "clearInterval")
}

// clear_timer_web is the body of the two `.Web` clears; `op` names the method in a
// thrown message, as Chrome's binding does. Two thin callbacks rather than reading the
// callee's `name`, which a page can redefine.
@(private = "file")
clear_timer_web :: proc(
	ctx: jsc.JSContextRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
	op: string,
) -> jsc.JSValueRef {
	// An omitted id is the IDL default, 0: no timer.
	if argument_count < 1 {
		return jsc.JSValueMakeUndefined(ctx)
	}

	n, ok := web_to_number(ctx, arguments[0], op, exception)

	if !ok {
		return nil
	}

	if x := webidl_long(n); x >= 1 {
		clear_timer_owned_id(ctx, u64(x))
	}

	return jsc.JSValueMakeUndefined(ctx)
}

// clear_timer_owned_id cancels handle `id` on the context's loop if a JS timer global
// created it. Owner-checked: a plain clear_timeout would run an internal handle's
// dispose for any id the script guessed (#92).
@(private = "file")
clear_timer_owned_id :: proc(ctx: jsc.JSContextRef, id: u64) {
	if loop := get_loop_from_ctx(ctx); loop != nil {
		eventloop.clear_timeout_owned(loop, eventloop.Timer_ID(id), js_callback_dispose)
	}
}
