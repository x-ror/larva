// Linux-only: the private-ABI host-call path is Linux's (host_function.odin).
#+build linux
package jsc

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
named_host :: proc "c" (global: rawptr, frame: [^]u64) -> i64 {
	return transmute(i64)JSValueMakeUndefined(JSContextRef(global))
}

// A host function's `.name` is the name it was given, whatever its script and length, and
// stays so after host_function_create has dropped its own reference to it: JSC took one.
// Making it takes nothing from the caller's temp arena.
@(test)
host_function_keeps_its_name :: proc(t: ^testing.T) {
	lava_jsc_init()
	gctx := JSGlobalContextCreate(nil)

	if !testing.expect(t, gctx != nil, "could not create a JSC global context") {
		return
	}

	defer JSGlobalContextRelease(gctx)
	ctx := cast(JSContextRef)gctx

	// The probe reads its environment switches through the temp arena, once per thread.
	if !testing.expect(t, host_calls_active(ctx), "private-ABI host-call path inactive") {
		return
	}

	// Around the 128-byte buffer a short name is terminated in, and past it.
	around: [4]cstring
	for length, i in ([?]int{126, 127, 128, 129}) {
		around[i] = strings.clone_to_cstring(strings.repeat("n", length, context.temp_allocator))
	}
	defer for name in around {
		delete(name)
	}

	names := [?]cstring{"plain", "né", "名前", "😀", around[0], around[1], around[2], around[3]}
	fns: [len(names)]JSObjectRef
	backing: [1]byte
	none: mem.Arena // too small for any name
	mem.arena_init(&none, backing[:])
	temp := context.temp_allocator
	for name, i in names {
		ok: bool
		// Only around the call: a failing expect formats its message in the temp arena.
		context.temp_allocator = mem.arena_allocator(&none)
		fns[i], ok = host_function_create(ctx, string(name), named_host, 0)
		context.temp_allocator = temp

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
