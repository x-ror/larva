package lava_runtime

import "base:runtime"
import "core:c"
import jsc "lava:pkg/jsc"

// queueMicrotask and the callback dispatcher (factory `(globalThis, reportUncaught,
// nativeShape) => {}`); see install_microtasks.
@(private = "file")
MICROTASK_PRELUDE :: #load("js/bootstrap/microtasks.js", string)

// install_microtasks evaluates MICROTASK_PRELUDE to a factory and calls it so it
// installs queueMicrotask and hands back the `dispatch` every event-loop callback runs
// through (invoke_user_callback). See js/bootstrap/microtasks.js for why queueMicrotask
// lives in JS on top of JSC's promise-job queue rather than the native event loop.
install_microtasks :: proc(ctx: jsc.JSContextRef, global: jsc.JSObjectRef) {
	override_dir := js_override_dir()
	factory := eval_internal_source(
		ctx,
		"lava:microtasks",
		override_dir,
		"js/bootstrap/microtasks.js",
		MICROTASK_PRELUDE,
	)

	if factory == nil || !jsc.JSValueIsObject(ctx, factory) {
		return
	}

	// A throw from a queueMicrotask callback is an uncaught exception (not an unhandled
	// rejection); the shim routes it here, the same path the timer trampoline uses for
	// async callbacks.
	report := make_native_function(ctx, "__lava_report_uncaught", microtask_report_uncaught_cb)

	if report == nil {
		return
	}

	// internal/native_shape, which queueMicrotask is defined through (#114): off the
	// module resolver, which no user code reaches; undefined without the loader.
	native_shape := jsc.JSValueMakeUndefined(ctx)

	if rs := get_state_from_ctx(ctx); rs != nil && rs.roots[.Loader] != nil {
		if shape := get_named(ctx, cast(jsc.JSObjectRef)rs.roots[.Loader], "nativeShape"); shape != nil {
			native_shape = shape
		}
	}

	args := [3]jsc.JSValueRef{cast(jsc.JSValueRef)global, cast(jsc.JSValueRef)report, native_shape}
	exception: jsc.JSValueRef
	exports := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)factory, nil, 3, raw_data(args[:]), &exception)

	if exception != nil {
		report_internal_exception(ctx, "lava:microtasks", exception)
		return
	}

	// The factory returns { dispatch, dispatchCleanups }. Stash both (GC-protected) on
	// Runtime_State; invoke_user_callback and deferred.odin drive them.
	if exports == nil || !jsc.JSValueIsObject(ctx, exports) {
		return
	}

	state := get_state_from_ctx(ctx)

	if state == nil {
		return
	}

	dispatch := get_named(ctx, cast(jsc.JSObjectRef)exports, "dispatch")
	cleanups := get_named(ctx, cast(jsc.JSObjectRef)exports, "dispatchCleanups")

	if cleanups != nil && jsc.JSValueIsObject(ctx, cleanups) {
		state_root_set(ctx, state, .Dispatch_Cleanups, cleanups)
	}

	if dispatch != nil && jsc.JSValueIsObject(ctx, dispatch) {
		state_root_set(ctx, state, .Dispatch, dispatch)
	}
}

// invoke_user_callback runs a user JS callback at an event-loop boundary (timer /
// I/O / fetch completion), THROUGH the microtask shim's `dispatch`, so every callback
// shows the same one runtime frame; JSC drains the promise jobs it queued when the
// call returns (the microtask checkpoint). `args`/`argc` are the
// callback's own arguments; there is no `this` parameter because every call site
// used the default receiver (NULL thisObject → global), which `dispatch` mirrors.
// Falls back to a direct call if the shim is absent (embedder bypass).
invoke_user_callback :: proc(
	ctx: jsc.JSContextRef,
	fn: jsc.JSObjectRef,
	args: [^]jsc.JSValueRef,
	argc: c.size_t,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	state := get_state_from_ctx(ctx)

	// A page a limit has ended runs nothing more: the rest of this tick's due timers,
	// immediates and I/O callbacks are skipped, not each handed a fresh watchdog
	// window (see vm_cpu_checkpoint).
	if state != nil && page_stop_if_killed(state) {
		return jsc.JSValueMakeUndefined(ctx)
	}

	if state == nil || state.roots[.Dispatch] == nil {
		result := jsc.JSObjectCallAsFunction(ctx, fn, nil, argc, args, exception)

		if state != nil {
			page_checkpoint(state, exception)
		}

		return result
	}

	// dispatch(fn, ...args): prepend the callback so the shim invokes it.
	n := int(argc) + 1
	dispatch_args := make([]jsc.JSValueRef, n, context.temp_allocator)
	dispatch_args[0] = cast(jsc.JSValueRef)fn
	for i in 0 ..< int(argc) {
		dispatch_args[i + 1] = args[i]
	}
	result := jsc.JSObjectCallAsFunction(
		ctx,
		cast(jsc.JSObjectRef)state.roots[.Dispatch],
		nil,
		c.size_t(n),
		raw_data(dispatch_args),
		exception,
	)

	if page_checkpoint(state, exception) {
		return jsc.JSValueMakeUndefined(ctx)
	}

	return result
}

// page_checkpoint charges the callback that just ran to the page's CPU budget and
// reports whether a limit has now ended the page. A kill's termination exception is
// dropped: the page is over, the caller reports the kill through Result.kill, and
// reporting it as an uncaught error too would print one "uncaught" per skipped entry.
//
// It is also where a runner page's tick learns its CPU quantum is spent (#35): it asks
// the loop to suspend the timers phase before the next due timer. Only the timers phase
// acts on the request; anywhere else it is dropped when the next timers phase starts.
page_checkpoint :: proc(state: ^Runtime_State, exception: ^jsc.JSValueRef) -> (killed: bool) {
	vm_cpu_checkpoint(state.vm)

	if state.loop != nil && vm_slice_spent(state.vm) {
		state.loop.yield_requested = true
	}

	if !page_stop_if_killed(state) {
		return false
	}

	if exception != nil {
		exception^ = nil
	}

	return true
}

// page_stop_if_killed stops the page's loop once a limit has ended it.
page_stop_if_killed :: proc(state: ^Runtime_State) -> bool {
	if vm_kill_reason(state.vm) == .None {
		return false
	}

	if state.loop != nil {
		state.loop.force_exit = true
	}

	return true
}

// microtask_report_uncaught_cb(error) reports a throw from a queueMicrotask
// callback as an uncaught exception and flags the process to exit
// non-zero — mirroring js_callback_trampoline's handling of a throwing timer.
@(private = "file")
microtask_report_uncaught_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()

	if argument_count >= 1 && !report_uncaught(ctx, arguments[0]) {
		mark_async_failed(ctx)
	}

	return jsc.JSValueMakeUndefined(ctx)
}
