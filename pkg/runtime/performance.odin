package lava_runtime

import "base:runtime"
import "core:c"
import "core:time"
import jsc "lava:pkg/jsc"

// make_performance_bindings hands internal/performance its clock: a monotonic now()
// and the timeOrigin it counts from (W3C High Resolution Time). The `performance`
// global and the Performance interface around them are JS (js/internal/performance.js);
// the clock is the one native piece, and these bindings reach that module alone, as its
// factory's fourth argument.
make_performance_bindings :: proc(ctx: jsc.JSContextRef, state: ^Runtime_State) -> jsc.JSObjectRef {
	bindings := jsc.JSObjectMake(ctx, nil, nil)
	inject_native_function(ctx, bindings, "now", performance_now_cb, arity = 0, constructible = false)
	set_named(ctx, bindings, "timeOrigin", jsc.JSValueMakeNumber(ctx, state.perf_time_origin_ms))
	return bindings
}

// performance_now_cb returns the high-resolution milliseconds (a fractional
// double) elapsed on the monotonic clock since the time origin.
@(private = "file")
performance_now_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	state := get_state_from_ctx(ctx)

	// The state goes with the context (destroy_runtime_state); no page code runs after it.
	if state == nil {
		return jsc.JSValueMakeNumber(ctx, 0)
	}

	ms := time.duration_milliseconds(time.tick_since(state.perf_origin))
	return jsc.JSValueMakeNumber(ctx, ms)
}
