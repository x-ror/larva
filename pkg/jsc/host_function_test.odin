// Linux-only: the private-ABI host-call path is Linux's (host_function.odin).
#+build linux
package jsc

import "core:testing"

@(private = "file")
named_host :: proc "c" (global: rawptr, frame: [^]u64) -> i64 {
	return transmute(i64)JSValueMakeUndefined(JSContextRef(global))
}

// A host function's `.name` is the name it was given, whatever its script, and stays so
// after host_function_create has dropped its own reference to it: JSC took one.
@(test)
host_function_keeps_its_name :: proc(t: ^testing.T) {
	lava_jsc_init()
	gctx := JSGlobalContextCreate(nil)

	if !testing.expect(t, gctx != nil, "could not create a JSC global context") {
		return
	}

	defer JSGlobalContextRelease(gctx)
	ctx := cast(JSContextRef)gctx
	names := [?]cstring{"plain", "né", "名前", "😀"}
	fns: [len(names)]JSObjectRef
	for name, i in names {
		ok: bool
		fns[i], ok = host_function_create(ctx, string(name), named_host, 0)

		if !testing.expectf(t, ok, "host_function_create declined %q", name) {
			return
		}

		JSValueProtect(ctx, JSValueRef(fns[i]))
	}
	defer for fn in fns {
		JSValueUnprotect(ctx, JSValueRef(fn))
	}

	// A name freed too early is a block these would land in.
	for _ in 0 ..< 1000 {
		_, _ = host_function_create(ctx, "other", named_host, 0)
		s := JSStringCreateWithUTF8CString("xxxxxxxxxx")
		JSStringRelease(s)
	}
	collect_garbage_now(ctx)

	key := JSStringCreateWithUTF8CString("name")
	defer JSStringRelease(key)
	for name, i in names {
		got := JSValueToStringCopy(ctx, JSObjectGetProperty(ctx, fns[i], key, nil), nil)
		defer JSStringRelease(got)
		testing.expectf(t, JSStringIsEqualToUTF8CString(got, name), "a function named %q reports another name", name)
	}
}
