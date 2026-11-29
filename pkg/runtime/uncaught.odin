package lava_runtime

import "base:runtime"
import "core:c"
import "core:os"
import jsc "lava:pkg/jsc"

// report_uncaught is HTML's "report an exception" for an error no page code caught: the
// window's `error` event first (internal/error_event), then, unless a handler canceled it,
// "Uncaught …" on stderr.
//
// Returns:
//   true when a handler canceled the event: the page handled the error, so nothing is
//   printed and the caller does not mark the page failed (mark_async_failed).
// Node:
//   n/a — Chrome 158, tests/dom/cases/dom-error-events.page: a script's, a microtask's
//   and a listener's throw each reach window.onerror; one it cancels is not logged.
report_uncaught :: proc(ctx: jsc.JSContextRef, exception: jsc.JSValueRef) -> (handled: bool) {
	if state := get_state_from_ctx(ctx); state != nil && state.roots[.Error_Reporter] != nil {
		args := [1]jsc.JSValueRef{exception}
		thrown: jsc.JSValueRef
		reporter := cast(jsc.JSObjectRef)state.roots[.Error_Reporter]
		result := jsc.JSObjectCallAsFunction(ctx, reporter, nil, 1, raw_data(args[:]), &thrown)

		// A throw out of the reporter itself (a limit's termination) leaves the error
		// unhandled: it is printed below.
		if thrown == nil && result != nil && jsc.JSValueToBoolean(ctx, result) {
			return true
		}
	}

	report_uncaught_print(ctx, exception)
	return false
}

// report_uncaught_print writes "Uncaught <error>" to stderr: an error no `error` handler
// canceled.
report_uncaught_print :: proc(ctx: jsc.JSContextRef, exception: jsc.JSValueRef) {
	msg, allocated := jsc_value_to_string_or_default(ctx, exception)
	defer if allocated {
		delete(msg, context.allocator)
	}
	process_write(os.stderr, "Uncaught ", msg, "\n")
}

// mark_async_failed records that the process should exit non-zero because an
// async callback threw or a promise rejected without a handler. resolve_exit_code
// reads it once the loop drains.
mark_async_failed :: proc(ctx: jsc.JSContextRef) {
	if state := get_state_from_ctx(ctx); state != nil {
		state.async_failed = true
	}
}

// unhandled_rejection_cb is registered with JavaScriptCore via
// JSGlobalContextSetUnhandledRejectionCallback. JSC invokes it as
// handler(promise, reason) at a microtask checkpoint when a rejected promise has
// no handler, matching Node's default --unhandled-rejections=throw behavior.
@(private = "file")
unhandled_rejection_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	reason := jsc.JSValueMakeUndefined(ctx)

	if argument_count >= 2 {
		reason = arguments[1]
	}

	// The window's `unhandledrejection` first (internal/error_event); one a handler
	// canceled is the page's to have handled: not printed, not a failure.
	if state := get_state_from_ctx(ctx); state != nil && state.roots[.Rejection_Reporter] != nil && argument_count >= 2 {
		thrown: jsc.JSValueRef
		reporter := cast(jsc.JSObjectRef)state.roots[.Rejection_Reporter]
		result := jsc.JSObjectCallAsFunction(ctx, reporter, nil, 2, arguments, &thrown)

		if thrown == nil && result != nil && jsc.JSValueToBoolean(ctx, result) {
			return jsc.JSValueMakeUndefined(ctx)
		}
	}

	msg, allocated := jsc_value_to_string_or_default(ctx, reason)
	defer if allocated {
		delete(msg, context.allocator)
	}
	process_write(os.stderr, "Uncaught (in promise) ", msg, "\n")
	mark_async_failed(ctx)
	return jsc.JSValueMakeUndefined(ctx)
}

// install_rejection_tracker registers unhandled_rejection_cb with the context so
// unhandled promise rejections surface to stderr and the exit code.
install_rejection_tracker :: proc(ctx: jsc.JSContextRef) {
	name := jsc.JSStringCreateWithUTF8CString("unhandledRejection")
	defer jsc.JSStringRelease(name)
	handler := jsc.JSObjectMakeFunctionWithCallback(ctx, name, unhandled_rejection_cb)

	if handler == nil {
		return
	}

	if state := get_state_from_ctx(ctx); state != nil {
		state_root_set(ctx, state, .Rejection_Handler, cast(jsc.JSValueRef)handler)
	}

	jsc.JSGlobalContextSetUnhandledRejectionCallback(cast(jsc.JSGlobalContextRef)ctx, handler, nil)
}
