package jsc

import "core:c"

when ODIN_OS == .Windows {
	// The WebKit Windows port's library.
	//
	// The Windows bootstrap keeps the prebuilt WebKit payload outside git under
	// .deps/webkit. Make its lib directory visible to the linker via the `LIB`
	// environment variable (or `-extra-linker-flags:"/LIBPATH:<dir>"`). If your build
	// uses a different library name, edit the path below.
	foreign import jsc_lib "system:JavaScriptCore.lib"
} else when ODIN_OS == .Darwin {
	foreign import jsc_lib "system:JavaScriptCore.framework"
} else {
	// The GTK port: `pkg-config --libs javascriptcoregtk-6.0`.
	foreign import jsc_lib "system:javascriptcoregtk-6.0"
}

// A global context is a context too: cast to JSContextRef where one is asked for, never the
// other way but for a ref that came from JSContextGetGlobalContext or a Create.
JSContextRef :: distinct rawptr
JSGlobalContextRef :: distinct rawptr

JSStringRef :: distinct rawptr
JSValueRef :: distinct rawptr
JSObjectRef :: distinct rawptr
JSClassRef :: distinct rawptr
// A context group is a JSC::VM: one GC heap, one lock, one microtask queue.
JSContextGroupRef :: distinct rawptr

// Called by the execution watchdog once a script has run past the group's limit.
// Return true to terminate it (it surfaces as an uncatchable termination exception).
JSShouldTerminateCallback :: #type proc "c" (ctx: JSContextRef, user_data: rawptr) -> bool

JSChar :: u16

JSType :: enum c.int {
	Undefined,
	Null,
	Boolean,
	Number,
	String,
	Object,
	Symbol,
}

// Order matches JavaScriptCore's JSTypedArrayType (JSTypedArray.h).
JSTypedArrayType :: enum c.int {
	Int8Array,
	Int16Array,
	Int32Array,
	Uint8Array,
	Uint8ClampedArray,
	Uint16Array,
	Uint32Array,
	Float32Array,
	Float64Array,
	ArrayBuffer,
	None,
}

JSClassAttributes :: enum c.uint {
	None                 = 0,
	NoAutomaticPrototype = 1 << 0,
}

JSPropertyAttribute :: enum c.uint {
	ReadOnly   = 1,
	DontEnum   = 2,
	DontDelete = 3,
}
JSPropertyAttributes :: bit_set[JSPropertyAttribute;c.uint]

JSObjectCallAsFunctionCallback :: proc "c" (
	ctx: JSContextRef,
	function: JSObjectRef,
	this_object: JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]JSValueRef,
	exception: ^JSValueRef,
) -> JSValueRef

JSObjectCallAsConstructorCallback :: proc "c" (
	ctx: JSContextRef,
	constructor: JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]JSValueRef,
	exception: ^JSValueRef,
) -> JSObjectRef

JSClassDefinition :: struct {
	version:             c.int,
	attributes:          JSClassAttributes,
	class_name:          cstring,
	parent_class:        JSClassRef,
	static_values:       ^JSStaticValue,
	static_functions:    ^JSStaticFunction,
	initialize:          proc "c" (ctx: JSContextRef, object: JSObjectRef),
	finalize:            proc "c" (object: JSObjectRef),
	has_property:        proc "c" (ctx: JSContextRef, object: JSObjectRef, property_name: JSStringRef) -> b32,
	get_property:        proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		property_name: JSStringRef,
		exception: ^JSValueRef,
	) -> JSValueRef,
	set_property:        proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		property_name: JSStringRef,
		value: JSValueRef,
		exception: ^JSValueRef,
	) -> b32,
	delete_property:     proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		property_name: JSStringRef,
		exception: ^JSValueRef,
	) -> b32,
	get_property_names:  proc "c" (ctx: JSContextRef, object: JSObjectRef, property_names: rawptr),
	call_as_function:    JSObjectCallAsFunctionCallback,
	call_as_constructor: JSObjectCallAsConstructorCallback,
	has_instance:        proc "c" (
		ctx: JSContextRef,
		constructor: JSObjectRef,
		possible_instance: JSValueRef,
		exception: ^JSValueRef,
	) -> b32,
	convert_to_type:     proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		type: JSType,
		exception: ^JSValueRef,
	) -> JSValueRef,
}

JSStaticValue :: struct {
	name:         cstring,
	get_property: proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		property_name: JSStringRef,
		exception: ^JSValueRef,
	) -> JSValueRef,
	set_property: proc "c" (
		ctx: JSContextRef,
		object: JSObjectRef,
		property_name: JSStringRef,
		value: JSValueRef,
		exception: ^JSValueRef,
	) -> b32,
	attributes:   JSPropertyAttributes,
}

JSStaticFunction :: struct {
	name:             cstring,
	call_as_function: JSObjectCallAsFunctionCallback,
	attributes:       JSPropertyAttributes,
}

@(default_calling_convention = "c")
foreign jsc_lib {
	JSGlobalContextCreate :: proc(global_object_class: JSClassRef) -> JSGlobalContextRef ---
	JSGlobalContextRelease :: proc(ctx: JSGlobalContextRef) ---
	// Context groups (one JSC::VM each). JSGlobalContextCreate makes a fresh VM per
	// context; Larva pools VMs per thread instead (pkg/runtime/vm_pool.odin).
	JSContextGroupCreate :: proc() -> JSContextGroupRef ---
	JSContextGroupRelease :: proc(group: JSContextGroupRef) ---
	JSGlobalContextCreateInGroup :: proc(group: JSContextGroupRef, global_object_class: JSClassRef) -> JSGlobalContextRef ---
	// Exported, but declared in WebKit's JSContextRefPrivate.h. The watchdog measures
	// time since the VM was entered; when `limit` seconds pass, `callback` decides
	// whether to terminate the running script. Per VM, per entry, not cumulative.
	JSContextGroupSetExecutionTimeLimit :: proc(group: JSContextGroupRef, limit: f64, callback: JSShouldTerminateCallback, ctx: rawptr) ---
	JSContextGroupClearExecutionTimeLimit :: proc(group: JSContextGroupRef) ---
	// Exported by JavaScriptCore (declared in WebKit's JSContextRefPrivate.h, not
	// the public C API headers). The handler is invoked as fn(promise, reason)
	// when a promise rejects with no handler at a microtask checkpoint.
	JSGlobalContextSetUnhandledRejectionCallback :: proc(ctx: JSGlobalContextRef, function: JSObjectRef, exception: ^JSValueRef) ---
	// A context group is JSC::VM* under the C API — used by host_function.odin to
	// pass VM& to the private JSFunction::create.
	JSContextGetGroup :: proc(ctx: JSContextRef) -> rawptr ---

	JSStringCreateWithUTF8CString :: proc(string: cstring) -> JSStringRef ---
	JSStringCreateWithCharacters :: proc(chars: [^]JSChar, num_chars: c.size_t) -> JSStringRef ---
	// Private API (JSStringRefPrivate.h): StringImpl without copying the buffer.
	// Buffer must outlive the JSString (no freer) — only for immortal/static data,
	// or for a window where the buffer is not freed until after JSStringRelease.
	JSStringCreateWithCharactersNoCopy :: proc(chars: [^]JSChar, num_chars: c.size_t) -> JSStringRef ---
	JSStringGetLength :: proc(string: JSStringRef) -> c.size_t ---
	JSStringGetCharactersPtr :: proc(string: JSStringRef) -> [^]JSChar ---
	JSStringGetMaximumUTF8CStringSize :: proc(string: JSStringRef) -> c.size_t ---
	JSStringGetUTF8CString :: proc(string: JSStringRef, buffer: [^]byte, buffer_size: c.size_t) -> c.size_t ---
	JSStringRelease :: proc(string: JSStringRef) ---
	JSStringIsEqualToUTF8CString :: proc(a: JSStringRef, b: cstring) -> bool ---

	JSValueMakeUndefined :: proc(ctx: JSContextRef) -> JSValueRef ---
	JSValueMakeNull :: proc(ctx: JSContextRef) -> JSValueRef ---
	JSValueMakeBoolean :: proc(ctx: JSContextRef, boolean: b32) -> JSValueRef ---
	JSValueMakeNumber :: proc(ctx: JSContextRef, number: f64) -> JSValueRef ---
	JSValueMakeString :: proc(ctx: JSContextRef, string: JSStringRef) -> JSValueRef ---
	JSValueMakeFromJSONString :: proc(ctx: JSContextRef, string: JSStringRef) -> JSValueRef ---

	JSValueGetType :: proc(ctx: JSContextRef, value: JSValueRef) -> JSType ---
	JSValueIsUndefined :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsNull :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsBoolean :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsNumber :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsString :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsObject :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsArray :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueIsStrictEqual :: proc(ctx: JSContextRef, a: JSValueRef, b: JSValueRef) -> bool ---

	JSValueToBoolean :: proc(ctx: JSContextRef, value: JSValueRef) -> bool ---
	JSValueToNumber :: proc(ctx: JSContextRef, value: JSValueRef, exception: ^JSValueRef) -> f64 ---
	JSValueToStringCopy :: proc(ctx: JSContextRef, value: JSValueRef, exception: ^JSValueRef) -> JSStringRef ---

	JSContextGetGlobalObject :: proc(ctx: JSContextRef) -> JSObjectRef ---

	JSObjectMake :: proc(ctx: JSContextRef, js_class: JSClassRef, data: rawptr) -> JSObjectRef ---
	JSObjectMakeFunctionWithCallback :: proc(ctx: JSContextRef, name: JSStringRef, call_as_function: JSObjectCallAsFunctionCallback) -> JSObjectRef ---
	JSObjectMakeArray :: proc(ctx: JSContextRef, argument_count: c.size_t, arguments: [^]JSValueRef, exception: ^JSValueRef) -> JSObjectRef ---
	JSObjectMakeError :: proc(ctx: JSContextRef, argument_count: c.size_t, arguments: [^]JSValueRef, exception: ^JSValueRef) -> JSObjectRef ---

	JSObjectGetProperty :: proc(ctx: JSContextRef, object: JSObjectRef, property_name: JSStringRef, exception: ^JSValueRef) -> JSValueRef ---
	JSObjectGetPropertyForKey :: proc(ctx: JSContextRef, object: JSObjectRef, property_key: JSValueRef, exception: ^JSValueRef) -> JSValueRef ---
	JSObjectSetProperty :: proc(ctx: JSContextRef, object: JSObjectRef, property_name: JSStringRef, value: JSValueRef, attributes: JSPropertyAttributes, exception: ^JSValueRef) ---
	JSObjectHasProperty :: proc(ctx: JSContextRef, object: JSObjectRef, property_name: JSStringRef) -> bool ---
	JSObjectDeleteProperty :: proc(ctx: JSContextRef, object: JSObjectRef, property_name: JSStringRef, exception: ^JSValueRef) -> bool ---
	JSObjectGetPropertyAtIndex :: proc(ctx: JSContextRef, object: JSObjectRef, property_index: c.uint, exception: ^JSValueRef) -> JSValueRef ---
	JSObjectSetPropertyAtIndex :: proc(ctx: JSContextRef, object: JSObjectRef, property_index: c.uint, value: JSValueRef, exception: ^JSValueRef) ---

	JSObjectCallAsFunction :: proc(ctx: JSContextRef, object: JSObjectRef, this_object: JSObjectRef, argument_count: c.size_t, arguments: [^]JSValueRef, exception: ^JSValueRef) -> JSValueRef ---
	JSObjectCallAsConstructor :: proc(ctx: JSContextRef, object: JSObjectRef, argument_count: c.size_t, arguments: [^]JSValueRef, exception: ^JSValueRef) -> JSObjectRef ---
	// A pending promise and its two resolving functions (JSObjectRef.h, public C API).
	JSObjectGetPrototype :: proc(ctx: JSContextRef, object: JSObjectRef) -> JSValueRef ---
	// DOM wrappers (pkg/runtime/dom.odin): one class supplies the private slot, the
	// interface prototype is set per wrapper, and the class is the natives' brand check.
	JSObjectSetPrototype :: proc(ctx: JSContextRef, object: JSObjectRef, value: JSValueRef) ---
	JSValueIsObjectOfClass :: proc(ctx: JSContextRef, value: JSValueRef, js_class: JSClassRef) -> bool ---
	JSGlobalContextRetain :: proc(ctx: JSGlobalContextRef) -> JSGlobalContextRef ---
	JSObjectMakeDeferredPromise :: proc(ctx: JSContextRef, resolve: ^JSObjectRef, reject: ^JSObjectRef, exception: ^JSValueRef) -> JSObjectRef ---
	JSValueIsInstanceOfConstructor :: proc(ctx: JSContextRef, value: JSValueRef, constructor: JSObjectRef, exception: ^JSValueRef) -> bool ---
	JSObjectIsFunction :: proc(ctx: JSContextRef, object: JSObjectRef) -> bool ---
	JSObjectIsConstructor :: proc(ctx: JSContextRef, object: JSObjectRef) -> bool ---

	JSObjectGetPrivate :: proc(object: JSObjectRef) -> rawptr ---
	JSObjectSetPrivate :: proc(object: JSObjectRef, data: rawptr) -> bool ---

	JSClassCreate :: proc(definition: ^JSClassDefinition) -> JSClassRef ---
	JSClassRetain :: proc(js_class: JSClassRef) -> JSClassRef ---
	JSClassRelease :: proc(js_class: JSClassRef) ---

	JSEvaluateScript :: proc(ctx: JSContextRef, script: JSStringRef, this_object: JSObjectRef, source_url: JSStringRef, starting_line_number: c.int, exception: ^JSValueRef) -> JSValueRef ---
	JSCheckScriptSyntax :: proc(ctx: JSContextRef, script: JSStringRef, source_url: JSStringRef, starting_line_number: c.int, exception: ^JSValueRef) -> bool ---
	JSGarbageCollect :: proc(ctx: JSContextRef) ---

	// GC protection — required to keep JS values (e.g. timer callbacks) alive
	// across event-loop turns while they are only referenced from native code.
	JSValueProtect :: proc(ctx: JSContextRef, value: JSValueRef) ---
	JSValueUnprotect :: proc(ctx: JSContextRef, value: JSValueRef) ---

	JSValueGetTypedArrayType :: proc(ctx: JSContextRef, value: JSValueRef, exception: ^JSValueRef) -> JSTypedArrayType ---
	JSObjectMakeTypedArrayWithBytesNoCopy :: proc(ctx: JSContextRef, array_type: JSTypedArrayType, bytes: rawptr, byte_length: c.size_t, byte_deallocator: proc "c" (bytes: rawptr, deallocator_context: rawptr), deallocator_context: rawptr, exception: ^JSValueRef) -> JSObjectRef ---
	JSObjectGetTypedArrayLength :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> c.size_t ---
	JSObjectGetTypedArrayBytesPtr :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> rawptr ---
	JSObjectGetTypedArrayByteLength :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> c.size_t ---
	JSObjectGetTypedArrayByteOffset :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> c.size_t ---
	JSObjectGetTypedArrayBuffer :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> JSObjectRef ---

	JSObjectMakeArrayBufferWithBytesNoCopy :: proc(ctx: JSContextRef, bytes: rawptr, byte_length: c.size_t, byte_deallocator: proc "c" (bytes: rawptr, deallocator_context: rawptr), deallocator_context: rawptr, exception: ^JSValueRef) -> JSObjectRef ---
	JSObjectGetArrayBufferBytesPtr :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> rawptr ---
	JSObjectGetArrayBufferByteLength :: proc(ctx: JSContextRef, object: JSObjectRef, exception: ^JSValueRef) -> c.size_t ---
}
