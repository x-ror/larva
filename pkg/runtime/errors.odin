package lava_runtime

import jsc "lava:pkg/jsc"

// Native-thrown errors are built in one place, so each is a real instance of the page's
// own error constructor. See docs/ARCHITECTURE.md §5.1.

// Error_Kind names the standard constructors native code throws. Each is captured at
// context init (capture_error_ctors).
Error_Kind :: enum {
	Error,
	Type_Error,
	Range_Error,
}

@(rodata)
@(private = "file")
ERROR_NAMES := [Error_Kind]string {
	.Error       = "Error",
	.Type_Error  = "TypeError",
	.Range_Error = "RangeError",
}

// capture_error_ctors snapshots and roots the standard error constructors from
// globalThis. page_create calls it once, right after the context is created and *before
// any user code runs*, so the captured references are the genuine intrinsics: a script
// that overwrites e.g. globalThis.RangeError cannot make a native failure run its code
// or throw a different object. The JSValueIs* / JSObjectIsConstructor predicates are
// ABI-safe (#159).
capture_error_ctors :: proc(ctx: jsc.JSContextRef, state: ^Runtime_State) {
	if state == nil {
		return
	}

	global := jsc.JSContextGetGlobalObject(ctx)
	for name, kind in ERROR_NAMES {
		ctor := get_named(ctx, global, name)

		if ctor != nil && jsc.JSValueIsObject(ctx, ctor) && jsc.JSObjectIsConstructor(ctx, cast(jsc.JSObjectRef)ctor) {
			root_fill(ctx, &state.error_ctors[kind], ctor)
		}
	}
}

// make_native_error builds a *real* instance of a JS error constructor carrying
// `message`, so `err instanceof TypeError` holds — not merely
// `err.name === "TypeError"`.
//
// The constructor comes from the ones captured at context init (capture_error_ctors),
// never from globalThis at throw time. A context with no Runtime_State (a bare
// embedder/test context) has none captured: it falls back to a base Error with `name`
// overridden.
make_native_error :: proc(ctx: jsc.JSContextRef, kind: Error_Kind, message: string) -> jsc.JSValueRef {
	msg := js_string_value(ctx, message)
	args := [1]jsc.JSValueRef{msg}

	if state := get_state_from_ctx(ctx); state != nil && state.error_ctors[kind] != nil {
		ctor := cast(jsc.JSObjectRef)state.error_ctors[kind]
		built := jsc.JSObjectCallAsConstructor(ctx, ctor, 1, raw_data(args[:]), nil)

		if built != nil {
			return cast(jsc.JSValueRef)built
		}
	}

	// Never invokes a user-reachable global — JSObjectMakeError is a protected intrinsic.
	err := cast(jsc.JSValueRef)jsc.JSObjectMakeError(ctx, 1, raw_data(args[:]), nil)

	if kind != .Error && jsc.JSValueIsObject(ctx, err) {
		set_named(ctx, cast(jsc.JSObjectRef)err, "name", js_string_value(ctx, ERROR_NAMES[kind]))
	}

	return err
}

// make_js_error builds a plain Error carrying `message`.
make_js_error :: proc(ctx: jsc.JSContextRef, message: string) -> jsc.JSValueRef {
	return make_native_error(ctx, .Error, message)
}

// value_is_bigint reports whether `value` is a primitive BigInt. BigInt is the
// only JS primitive type absent from JSValueGetType's enum, so it is detected by
// elimination: a value that is neither an object nor any of the enumerated
// primitive types must be a BigInt. This holds regardless of whether a given JSC
// build reports a BigInt as .Object or as an out-of-enum value. A BigInt *wrapper
// object* (Object(10n)) is a real object and is handled as such, not here.
@(private)
value_is_bigint :: proc(ctx: jsc.JSContextRef, value: jsc.JSValueRef) -> bool {
	if jsc.JSValueIsObject(ctx, value) {
		return false
	}
	#partial switch jsc.JSValueGetType(ctx, value) {
	case .Undefined, .Null, .Boolean, .Number, .String, .Symbol:
		return false
	}
	return true
}
