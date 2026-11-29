package lava_runtime

import "core:c"
import "core:sync"
import "core:time"
import jsc "lava:pkg/jsc"

// The Performance API clock origin. perf_origin_tick anchors the monotonic
// high-resolution timer (performance.now); perf_time_origin_ms is the wall-clock
// Unix epoch at that anchor (performance.timeOrigin), so
// timeOrigin + now() approximates Date.now(). Captured once per process.
@(private = "file")
perf_once: sync.Once
@(private = "file")
perf_origin_tick: time.Tick
@(private = "file")
perf_time_origin_ms: f64

// perf_init captures the process-wide clock origin exactly once. Guarded by sync.Once (perf_once) so
// N workers (Slice 3a) racing their first make_performance_bindings neither double-init nor tear the
// values; a single shared origin is intentional — performance.now() stays comparable across workers.
@(private = "file")
perf_init :: proc() {
	perf_origin_tick = time.tick_now()
	perf_time_origin_ms = f64(time.to_unix_nanoseconds(time.now())) / 1e6
}

// make_performance_bindings hands internal/performance its clock: a monotonic now()
// and the timeOrigin it counts from (W3C High Resolution Time). The `performance`
// global and the Performance interface around them are JS (js/internal/performance.js);
// the clock is the one native piece, and these bindings reach that module alone, as its
// factory's fourth argument.
make_performance_bindings :: proc(ctx: jsc.JSContextRef) -> jsc.JSObjectRef {
	sync.once_do(&perf_once, perf_init)

	bindings := jsc.JSObjectMake(ctx, nil, nil)
	inject_native_function(ctx, bindings, "now", performance_now_cb, arity = 0, constructible = false)
	set_named(ctx, bindings, "timeOrigin", jsc.JSValueMakeNumber(ctx, perf_time_origin_ms))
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
	ms := time.duration_milliseconds(time.tick_since(perf_origin_tick))
	return jsc.JSValueMakeNumber(ctx, ms)
}
