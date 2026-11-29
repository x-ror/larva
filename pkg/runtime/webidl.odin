package lava_runtime

import "core:math"
import "core:strings"
import jsc "lava:pkg/jsc"

// webidl_long is WebIDL's ConvertToInt for `long` on a number ToNumber produced: NaN
// and ±Infinity are 0; otherwise truncate, take it modulo 2^32 and read the result as
// signed. Every step stays in f64, where these magnitudes are exact, so no float→int
// conversion sees an out-of-range value; the result is an integer in [-2^31, 2^31 - 1].
webidl_long :: proc(n: f64) -> f64 {
	if !math.is_nan(n) && !math.is_inf(n) {
		x := math.mod(math.trunc(n), 4294967296)

		if x < 0 {
			x += 4294967296
		}

		if x >= 2147483648 {
			x -= 4294967296
		}

		return x
	}

	return 0
}

// web_to_number is ECMAScript ToNumber as a WebIDL binding runs it: ToPrimitive with
// the number hint, then a BigInt or a Symbol primitive is refused. JSValueToNumber
// alone is not that — the C API converts a BigInt, wrapped or not, where ToNumber
// throws — so the primitive step is done here and JSValueToNumber only ever sees a
// primitive it converts without running page code. false: a throw is in `exception`.
web_to_number :: proc(ctx: jsc.JSContextRef, v: jsc.JSValueRef, op: string, exception: ^jsc.JSValueRef) -> (f64, bool) {
	p := v

	if jsc.JSValueIsObject(ctx, v) {
		ok: bool
		p, ok = web_to_primitive(ctx, cast(jsc.JSObjectRef)v, op, exception)

		if !ok {
			return 0, false
		}
	}

	if value_is_bigint(ctx, p) {
		return 0, web_throw_type_error(ctx, op, "Cannot convert a BigInt value to a number", exception)
	}

	if jsc.JSValueGetType(ctx, p) == .Symbol {
		return 0, web_throw_type_error(ctx, op, "Cannot convert a Symbol value to a number", exception)
	}

	return jsc.JSValueToNumber(ctx, p, nil), true
}

// web_to_primitive is ToPrimitive(obj, "number"): a callable Symbol.toPrimitive is
// called with "number", else valueOf then toString, the first non-object result wins.
// The page's own errors from those calls propagate as they are; the failures the
// algorithm itself raises are prefixed TypeErrors. Without a captured Symbol.toPrimitive
// (a context install_globals did not set up as `.Web`) only the valueOf/toString step
// runs. The values held across the calls are locals of this native frame, which JSC
// scans conservatively, and the argument itself is rooted by the caller.
@(private = "file")
web_to_primitive :: proc(
	ctx: jsc.JSContextRef,
	obj: jsc.JSObjectRef,
	op: string,
	exception: ^jsc.JSValueRef,
) -> (
	jsc.JSValueRef,
	bool,
) {
	thrown: jsc.JSValueRef
	state := get_state_from_ctx(ctx)

	if state != nil && state.roots[.Symbol_To_Primitive] != nil {
		exotic := jsc.JSObjectGetPropertyForKey(ctx, obj, state.roots[.Symbol_To_Primitive], &thrown)

		if thrown != nil {
			return nil, web_rethrow(thrown, exception)
		}

		if exotic != nil && !jsc.JSValueIsUndefined(ctx, exotic) && !jsc.JSValueIsNull(ctx, exotic) {
			if !jsc.JSValueIsObject(ctx, exotic) || !jsc.JSObjectIsFunction(ctx, cast(jsc.JSObjectRef)exotic) {
				return nil, web_throw_type_error(ctx, op, "Symbol.toPrimitive is not a function", exception)
			}

			hint := [1]jsc.JSValueRef{js_string_value(ctx, "number")}
			r := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)exotic, obj, 1, raw_data(hint[:]), &thrown)

			if thrown != nil {
				return nil, web_rethrow(thrown, exception)
			}

			if r == nil || jsc.JSValueIsObject(ctx, r) {
				return nil, web_throw_type_error(ctx, op, "Cannot convert object to primitive value", exception)
			}

			return r, true
		}
	}

	for name in ([2]cstring{"valueOf", "toString"}) {
		key := jsc.JSStringCreateWithUTF8CString(name)
		method := jsc.JSObjectGetProperty(ctx, obj, key, &thrown)
		jsc.JSStringRelease(key)

		if thrown != nil {
			return nil, web_rethrow(thrown, exception)
		}

		if method == nil || !jsc.JSValueIsObject(ctx, method) || !jsc.JSObjectIsFunction(ctx, cast(jsc.JSObjectRef)method) {
			continue
		}

		r := jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)method, obj, 0, nil, &thrown)

		if thrown != nil {
			return nil, web_rethrow(thrown, exception)
		}

		if r != nil && !jsc.JSValueIsObject(ctx, r) {
			return r, true
		}
	}

	return nil, web_throw_type_error(ctx, op, "Cannot convert object to primitive value", exception)
}

// web_throw_type_error stores the TypeError a Window binding throws for `op` in
// `exception` and returns false, for `return 0, web_throw_type_error(…)`.
web_throw_type_error :: proc(ctx: jsc.JSContextRef, op, detail: string, exception: ^jsc.JSValueRef) -> bool {
	if exception != nil {
		message := strings.concatenate({"Failed to execute '", op, "' on 'Window': ", detail})
		defer delete(message)
		exception^ = make_native_error(ctx, .Type_Error, message)
	}

	return false
}

// capture_symbol_to_primitive keeps the realm's Symbol.toPrimitive on Runtime_State for
// web_to_primitive. Called from install_globals, before any page code runs, so the
// global `Symbol` it reads is the intrinsic. One protect, released in
// destroy_runtime_state; a second install on the same context keeps the first.
capture_symbol_to_primitive :: proc(ctx: jsc.JSContextRef, global: jsc.JSObjectRef) {
	state := get_state_from_ctx(ctx)

	if state == nil || state.roots[.Symbol_To_Primitive] != nil {
		return
	}

	symbol_ctor := get_named(ctx, global, "Symbol")

	if symbol_ctor == nil || !jsc.JSValueIsObject(ctx, symbol_ctor) {
		return
	}

	key := get_named(ctx, cast(jsc.JSObjectRef)symbol_ctor, "toPrimitive")

	if key == nil || jsc.JSValueGetType(ctx, key) != .Symbol {
		return
	}

	state_root_set(ctx, state, .Symbol_To_Primitive, key)
}

// web_rethrow passes a page-thrown error through unchanged and returns false.
@(private = "file")
web_rethrow :: proc(thrown: jsc.JSValueRef, exception: ^jsc.JSValueRef) -> bool {
	if exception != nil {
		exception^ = thrown
	}

	return false
}
