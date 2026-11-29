// Linux-only: written against the WebKitGTK RunLoop and its timer; the timerfd census
// that read /proc/self/fd here is repeated_eval_reuses_pooled_vm_census
// (runtime_serial_test.odin).
#+build linux
package lava_runtime

import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import jsc "lava:pkg/jsc"

@(private = "file")
eval_source :: proc(ctx: jsc.JSContextRef, src: cstring) -> (ok: bool) {
	s := jsc.JSStringCreateWithUTF8CString(src)
	defer jsc.JSStringRelease(s)
	exc: jsc.JSValueRef
	jsc.JSEvaluateScript(ctx, s, nil, nil, 1, &exc)
	return exc == nil
}

// A JSC VM's timerfd outlived the VM for as long as the thread's RunLoop was not
// iterated (bench/jsc-vm; vm_pool_releases_its_timerfds pins that it now closes). eval
// used to create a VM per call, so a process running many evals grew one fd per eval.
// With pooled VMs the count must stay flat after the first.
@(test)
repeated_eval_reuses_pooled_vm :: proc(t: ^testing.T) {
	run_one :: proc(t: ^testing.T) {
		result := eval("globalThis.x = [1, 2, 3].map(n => n * 2).join(',');", "<vm-pool-test>", .Virtual, false)
		defer result_destroy(&result)
		testing.expect_value(t, result.status, Status.Ok)
	}
	run_one(t)
	_, created_before, _ := vm_pool_stats(thread_vm_pool())
	for _ in 0 ..< 40 {
		run_one(t)
	}
	busy, created_after, _ := vm_pool_stats(thread_vm_pool())
	// The pool counters hold under any runner; the timerfd census needs one thread and
	// lives in repeated_eval_reuses_pooled_vm_census (runtime_serial_test.odin).
	testing.expect_value(t, created_after, created_before)
	testing.expect_value(t, busy, 0)
}

// The execution limit stops a runaway entry, records that the watchdog did it, and
// leaves the VM usable for the next context.
@(test)
vm_entry_limit_terminates_runaway_script :: proc(t: ^testing.T) {
	pool: VM_Pool
	vm_pool_init(&pool, 1, context.allocator)
	defer vm_pool_destroy(&pool)

	vm, err := vm_acquire(&pool)
	testing.expect_value(t, err, VM_Pool_Error.None)

	if vm == nil {
		return
	}

	vm_set_entry_limit(vm, 100 * time.Millisecond)

	ctx := vm_create_context(vm, nil)
	testing.expect(t, !eval_source(cast(jsc.JSContextRef)ctx, "while (true) {}"), "runaway script was not terminated")
	testing.expect(t, vm.kill == .Entry_Limit, "termination not attributed to the watchdog")
	jsc.JSGlobalContextRelease(ctx)
	vm_release(vm)

	vm2, err2 := vm_acquire(&pool)
	testing.expect_value(t, err2, VM_Pool_Error.None)
	testing.expect(t, vm2 == vm, "pool did not reuse its only VM")
	testing.expect(t, vm2.kill == .None, "kill not cleared on acquire")
	ctx2 := vm_create_context(vm2, nil)
	// Released VMs drop their limit, so a long-but-finite script now completes. The kill
	// latched the watchdog at its 1 ms floor, so the script spins on thread CPU, not
	// wall time (spin_thread_cpu says why).
	testing.expect(t, spin_thread_cpu(t, ctx2), "limit leaked past vm_release")
	jsc.JSGlobalContextRelease(ctx2)
	vm_release(vm2)
}

@(test)
vm_pool_respects_capacity :: proc(t: ^testing.T) {
	pool: VM_Pool
	vm_pool_init(&pool, 2, context.allocator)
	defer vm_pool_destroy(&pool)
	a, _ := vm_acquire(&pool)
	b, _ := vm_acquire(&pool)
	c, err := vm_acquire(&pool)
	testing.expect(t, c == nil, "acquired beyond capacity")
	testing.expect_value(t, err, VM_Pool_Error.Exhausted)
	vm_release(a)
	d, err2 := vm_acquire(&pool)
	testing.expect_value(t, err2, VM_Pool_Error.None)
	testing.expect(t, d == a, "released VM was not reused")
	busy, created, _ := vm_pool_stats(&pool)
	testing.expect_value(t, busy, 2)
	testing.expect_value(t, created, 2)
	vm_release(b)
	vm_release(d)
}

// Reuse order follows RELEASE order, not acquire order: the VM that went idle last
// has the warmest CodeCache. Acquire a then b, release b then a — a was released
// last, so it is the one handed out next.
@(test)
vm_pool_reuses_most_recently_released :: proc(t: ^testing.T) {
	pool: VM_Pool
	vm_pool_init(&pool, 2, context.allocator)
	defer vm_pool_destroy(&pool)
	a, _ := vm_acquire(&pool)
	b, _ := vm_acquire(&pool)

	if a == nil || b == nil {
		testing.fail_now(t, "could not create two VMs")
	}

	vm_release(b)
	vm_release(a)
	next, err := vm_acquire(&pool)
	testing.expect_value(t, err, VM_Pool_Error.None)
	testing.expect(t, next == a, "acquire returned the VM released first, not the one released last")
	vm_release(next)
}

// vm_pool_destroy returns everything the pool allocated — the VM records and the
// array backing — through the pool's own allocator. A tracking allocator bound as
// the pool's allocator sees every one of them, so anything left is a leak.
@(test)
vm_pool_destroy_frees_through_pool_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	pool: VM_Pool
	vm_pool_init(&pool, 2, mem.tracking_allocator(&track))
	a, _ := vm_acquire(&pool)
	b, _ := vm_acquire(&pool)
	vm_release(a)
	vm_release(b)
	testing.expect(t, len(track.allocation_map) > 0, "the pool allocated nothing through its allocator")
	vm_pool_destroy(&pool)
	testing.expectf(
		t,
		len(track.allocation_map) == 0,
		"vm_pool_destroy leaked %d allocation(s)",
		len(track.allocation_map),
	)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// A thread whose pool is full must not be told to install JavaScriptCoreGTK: the
// runtime is present, the VMs are just all busy. eval reports the pool error.
@(test)
eval_reports_exhausted_vm_pool :: proc(t: ^testing.T) {
	pool := thread_vm_pool()
	held: [dynamic]^VM
	defer delete(held)
	for {
		vm, err := vm_acquire(pool)

		if err != .None {
			break
		}

		append(&held, vm)
	}
	// Release, then drop the whole thread pool, so the 16 VMs this test forced into
	// existence do not idle under every later test on this runner thread. Also the
	// worker-exit path (thread_vm_pool_destroy) run on a pool that has been used.
	defer {
		for vm in held {
			vm_release(vm)
		}
		thread_vm_pool_destroy()
		busy, _, _ := vm_pool_stats(thread_vm_pool())
		testing.expect_value(t, busy, 0)
	}

	result := eval("1", "<vm-pool-exhausted-test>", .Virtual, false)
	defer result_destroy(&result)
	testing.expect(t, result.status != .Ok, "eval ran with every pooled VM busy")
	testing.expectf(t, strings.contains(result.message, "VM pool exhausted"), "unexpected message: %q", result.message)
	testing.expect(
		t,
		!strings.contains(result.message, "JavaScriptCoreGTK"),
		"pool exhaustion reported as a missing runtime",
	)

	// A page refused for want of a VM has no context to close a loop with: page_close
	// must find none, and none of its descriptors may have been opened.
	page: Page
	testing.expect(t, !page_create(&page, loop = {clock = .Real_Time}), "a page was made with every pooled VM busy")
	testing.expectf(
		t,
		page.loop == nil && page.own_loop.backend == .Unavailable,
		"the refused page made a loop: %v, backend %v",
		page.loop,
		page.own_loop.backend,
	)
	refused := page_close(&page)
	result_destroy(&refused)
}

// JSC's job queue belongs to the VM, not the context. When the watchdog cuts an
// endless promise-job chain, the leftover jobs run during the next C-API exit or two on
// the VM — and then never again. The page runner relies on that: page_close makes
// several C-API calls on the dead page's context (unprotects, the context release)
// before the VM goes back to the pool, so the leftovers run inside the dead page's
// teardown, never in the next page's entry. This pins the JSC behaviour, so a JSC
// upgrade that changes it fails here. Measured on libjavascriptcoregtk-6.0 2.52: the
// leftovers ran ~650k jobs during the first property read after the cut, none after.
@(private = "file")
read_n :: proc(ctx: jsc.JSGlobalContextRef) -> f64 {
	c := cast(jsc.JSContextRef)ctx
	k := jsc.JSStringCreateWithUTF8CString("n")
	defer jsc.JSStringRelease(k)
	return jsc.JSValueToNumber(c, jsc.JSObjectGetProperty(c, jsc.JSContextGetGlobalObject(c), k, nil), nil)
}

@(test)
vm_watchdog_cut_job_chain_does_not_outlive_the_next_api_exits :: proc(t: ^testing.T) {
	pool: VM_Pool
	vm_pool_init(&pool, 1, context.allocator)
	defer vm_pool_destroy(&pool)
	vm, _ := vm_acquire(&pool)

	if vm == nil {
		testing.fail_now(t, "no VM")
	}

	defer vm_release(vm)
	vm_set_entry_limit(vm, 50 * time.Millisecond)
	ctx1 := vm_create_context(vm, nil)
	defer jsc.JSGlobalContextRelease(ctx1)
	eval_source(cast(jsc.JSContextRef)ctx1, "globalThis.n = 0; (function f() { n++; Promise.resolve().then(f); })();")
	testing.expect(t, vm.kill == .Entry_Limit, "the chain was not cut by the watchdog")
	// Stand-ins for page_close's own C-API calls on the dead context.
	read_n(ctx1)
	read_n(ctx1)
	settled := read_n(ctx1)
	// The next page gets this VM through vm_release, which clears the watchdog — and
	// with it the 1 ms floor a kill latches (vm_watchdog_terminate). Model that, or the
	// stand-in "next page" below is cut at 1 ms for the first page's kill.
	vm_set_entry_limit(vm, 0)
	ctx2 := vm_create_context(vm, nil)
	defer jsc.JSGlobalContextRelease(ctx2)
	testing.expect(t, eval_source(cast(jsc.JSContextRef)ctx2, "var s = Date.now(); while (Date.now() - s < 20) {}"), "second context failed")
	testing.expectf(
		t,
		read_n(ctx1) == settled,
		"the cut chain ran again in another context's entry (n %v -> %v)",
		settled,
		read_n(ctx1),
	)
}
