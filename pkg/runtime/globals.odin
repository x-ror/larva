package lava_runtime

import "core:c"
import "core:strings"
import eventloop "lava:pkg/eventloop"
import jsc "lava:pkg/jsc"

// queueMicrotask is installed from JS (MICROTASK_PRELUDE) rather than as a native
// callback: it lives inside JSC's promise-job queue. See install_microtasks and
// js/bootstrap/microtasks.js.

// get_named reads object[name], returning nil on allocation failure. Mirror of
// set_named.
get_named :: proc(ctx: jsc.JSContextRef, object: jsc.JSObjectRef, name: string) -> jsc.JSValueRef {
	c_name, err := strings.clone_to_cstring(name, context.temp_allocator)

	if err != nil {
		return nil
	}

	js_name := jsc.JSStringCreateWithUTF8CString(c_name)
	defer jsc.JSStringRelease(js_name)
	return jsc.JSObjectGetProperty(ctx, object, js_name, nil)
}

// callback_arg returns the argument as a callable function object, or nil.
callback_arg :: proc(ctx: jsc.JSContextRef, value: jsc.JSValueRef) -> jsc.JSObjectRef {
	if !jsc.JSValueIsObject(ctx, value) {
		return nil
	}

	obj := cast(jsc.JSObjectRef)value

	if !jsc.JSObjectIsFunction(ctx, obj) {
		return nil
	}

	return obj
}

// install_globals wires the Window global surface (console, timers, queueMicrotask,
// performance, globalThis and every Web API global the loader installs) onto the
// context's global object. Timer functions are no-ops when no event loop is bound.
install_globals :: proc(ctx: jsc.JSContextRef, loop: ^eventloop.Loop) {
	global := jsc.JSContextGetGlobalObject(ctx)

	set_named(ctx, global, "globalThis", cast(jsc.JSValueRef)global)

	// Chrome's shapes (Chrome 158, tests/web/cases/shape-operations): 1 for the two
	// setters, 0 for the two cancels, and none of the four is a constructor, as no WebIDL
	// operation is (#114).
	inject_native_function(ctx, global, "setTimeout", set_timeout_cb, arity = 1, constructible = false)
	inject_native_function(ctx, global, "setInterval", set_interval_cb, arity = 1, constructible = false)
	inject_native_function(ctx, global, "clearTimeout", clear_timeout_web_cb, arity = 0, constructible = false)
	inject_native_function(ctx, global, "clearInterval", clear_interval_web_cb, arity = 0, constructible = false)
	capture_symbol_to_primitive(ctx, global)

	install_console(ctx, global)
	install_internal_modules(ctx, global)
	install_microtasks(ctx, global)
	install_rejection_tracker(ctx)
}

// make_native_function wraps an Odin callback as a standalone JS function value
// without binding it to any object — the caller decides where (if anywhere) it
// is reachable from.
make_native_function :: proc(
	ctx: jsc.JSContextRef,
	name: string,
	callback: jsc.JSObjectCallAsFunctionCallback,
) -> jsc.JSObjectRef {
	c_name, err := strings.clone_to_cstring(name, context.temp_allocator)

	if err != nil {
		return nil
	}

	js_name := jsc.JSStringCreateWithUTF8CString(c_name)
	defer jsc.JSStringRelease(js_name)
	return jsc.JSObjectMakeFunctionWithCallback(ctx, js_name, callback)
}

set_named :: proc(ctx: jsc.JSContextRef, object: jsc.JSObjectRef, name: string, value: jsc.JSValueRef) {
	c_name, err := strings.clone_to_cstring(name, context.temp_allocator)

	if err != nil {
		return
	}

	js_name := jsc.JSStringCreateWithUTF8CString(c_name)
	defer jsc.JSStringRelease(js_name)
	jsc.JSObjectSetProperty(ctx, object, js_name, value, {}, nil)
}

// Builds the array by setting each element as it is created. Parking freshly-made
// JSValueRefs in a temp_allocator slice and passing them to JSObjectMakeArray in one shot
// is a use-after-free: that slice is in Odin heap memory, which JSC's conservative GC does
// NOT scan (only the machine stack + registers), so the elements are unrooted GC cells and
// a collection mid-build frees them. Setting into the array immediately keeps each rooted.
// The node:http server's parseRequest (http.odin, since deleted) crashed on exactly this pattern.
build_string_array :: proc(ctx: jsc.JSContextRef, items: []string) -> jsc.JSObjectRef {
	arr := jsc.JSObjectMakeArray(ctx, 0, nil, nil)
	for item, i in items {
		jsc.JSObjectSetPropertyAtIndex(ctx, arr, c.uint(i), js_string_value(ctx, item), nil)
	}
	return arr
}
