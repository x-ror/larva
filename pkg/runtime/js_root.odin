package lava_runtime

import jsc "lava:pkg/jsc"

// GC-root slot helpers — ONE way to pair a JSValueProtect with its release.
//
// A "slot" is a struct field holding a JS object the native side must keep
// alive across loop turns (a callback, a handle backed by JSObjectSetPrivate).
// The invariant these helpers enforce mechanically is the one the codebase
// otherwise re-derives by hand at every site: a slot is EITHER nil OR holds a
// protected object, so clearing is idempotent, teardown can never double-
// unprotect, and a new field added to a constructor cannot silently leak its
// root as long as its teardown lists the slot once.
//
// js_root_set fills an EMPTY slot (protects fn, nil-safe). js_root_clear
// unprotects and nils. js_root_clear_private additionally severs the object's
// private back-pointer BEFORE dropping the root — for handles JS may still
// reach after the native owner is freed (a later call must no-op on a nil
// private rather than dereference freed memory).

// State_Root names the values Runtime_State keeps rooted from the page's installation to
// its end. Each is captured before page code runs, so it is the engine's or the runtime's
// own, and is nil when its installer did not get that far.
State_Root :: enum {
	// The module loader's handle (bootstrap/loader.js). Never reachable from page code;
	// install_microtasks reads internal/native_shape off it.
	Loader,
	// The function registered with JSC for unhandled promise rejections.
	Rejection_Handler,
	// internal/error_event's reporters (deferred_set_reporters_cb): report_uncaught fires
	// the window's `error` through the first, unhandled_rejection_cb its
	// `unhandledrejection` through the second. Each answers true when a handler canceled
	// the event.
	Error_Reporter,
	Rejection_Reporter,
	// The microtask shim's `dispatch` (js/bootstrap/microtasks.js): every event-loop
	// callback runs through it (invoke_user_callback), so its stack shows the same one
	// frame of the runtime whatever scheduled it.
	Dispatch,
	// The same shim's dispatchCleanups: runs one FinalizationRegistry's due cleanups as
	// one task (deferred.odin).
	Dispatch_Cleanups,
	// web_to_primitive's key for the WebIDL ToNumber of a timer id. A well-known symbol
	// cannot be replaced, but globalThis.Symbol can, so it is not read at call time.
	Symbol_To_Primitive,
	// FinalizationRegistry's routing (deferred.odin): the engine's constructor, the
	// module's cleanup wrapper and Reflect.construct.
	FR_Engine,
	FR_Wrap,
	FR_Construct,
	// WebAssembly (wasm.odin): the engine's Module and Instance constructors, and
	// WebAssembly.Module.imports, the brand check instantiate uses.
	Wasm_Module,
	Wasm_Instance,
	Wasm_Brand,
}

// state_root_set fills a root of `state`. A root is written once: a second write would be
// an installer run twice, and what it replaced would stay protected.
state_root_set :: proc(ctx: jsc.JSContextRef, state: ^Runtime_State, root: State_Root, value: jsc.JSValueRef) {
	root_fill(ctx, &state.roots[root], value)
}

// root_fill protects `value` in an EMPTY slot.
root_fill :: proc(ctx: jsc.JSContextRef, slot: ^jsc.JSValueRef, value: jsc.JSValueRef) {
	assert(slot^ == nil, "a root is set once")
	assert(value != nil, "a root holds a value")
	slot^ = value
	jsc.JSValueProtect(ctx, value)
}

js_root_set :: proc(ctx: jsc.JSContextRef, slot: ^jsc.JSObjectRef, fn: jsc.JSObjectRef) {
	assert(slot^ == nil, "js_root_set requires an empty slot (clear it first)")
	slot^ = fn

	if fn != nil {
		jsc.JSValueProtect(ctx, cast(jsc.JSValueRef)fn)
	}
}

js_root_clear :: proc(ctx: jsc.JSContextRef, slot: ^jsc.JSObjectRef) {
	if slot^ == nil {
		return
	}

	jsc.JSValueUnprotect(ctx, cast(jsc.JSValueRef)slot^)
	slot^ = nil
}

js_root_clear_private :: proc(ctx: jsc.JSContextRef, slot: ^jsc.JSObjectRef) {
	if slot^ == nil {
		return
	}

	jsc.JSObjectSetPrivate(slot^, nil)
	jsc.JSValueUnprotect(ctx, cast(jsc.JSValueRef)slot^)
	slot^ = nil
}
