// Linux-only by mechanism, not by convenience: the private-ABI host-call path is
// compiled only for Linux (pkg/jsc/host_function.odin), so off Linux the registry
// this pins is permanently empty and the defect cannot occur.
#+build linux
package lava_runtime

import "core:testing"
import jsc "lava:pkg/jsc"
import eventloop "lava:pkg/runtime/eventloop"

// Proves that a thread can run many lava.eval calls in a row and that each one gives
// back everything it rooted. A Lava-only test: it is about our own JSC context
// lifetime, which no page can observe.
//
// The defect it pins (#317): pkg/runtime/host_natives.odin caches host-registered
// function objects in a thread-local map keyed by {context pointer, callback, name},
// each entry holding a JSValueProtect on its function. Nothing used to drop those
// entries when a context was destroyed, and JSC hands the same address to a later
// JSGlobalContextCreate — so the key collided with a dead context's entry and the
// cache returned a JSObjectRef into freed memory. destroy_runtime_state now sweeps
// the context's entries (host_natives_release_context) while it is still alive.
//
// What makes the missing sweep visible here is the protect count, not the script:
// eval runs in the thread's pooled VM, which outlives the context, so an un-swept
// entry keeps its function protected — alive, and a stale hit on it still dispatches
// correctly by accident. Every eval without the sweep therefore leaves the VM's
// protectedObjectCount higher than it found it (measured with the sweep call deleted
// from destroy_runtime_state: 72 -> 336 over the 11 evals after the warm-up, +24 per
// eval of the script below), which is the assertion that fails. The script calls through cached host
// natives (the codecs behind TextDecoder, atob and URL's host parse) so there are
// entries to sweep; its status and exit code still catch a cache that hands back
// the wrong function.
REPEATED_EVAL_SOURCE :: `
'use strict';
const s = new TextDecoder().decode(new Uint8Array([0x41, 0x42]));
if (atob('YWFh') !== 'aaa') throw new Error('codec');
if (s !== 'AB') throw new Error('decode');
if (new URL('http://%C3%BCber.example/').hostname !== 'xn--ber-goa.example')
  throw new Error('url');
`

@(test)
repeated_eval_stays_correct :: proc(t: ^testing.T) {
	// The registry only holds entries when the private-ABI host-call path resolved.
	// If the probe ever misses (a JSC upgrade renaming the mangled symbol it
	// dlsyms), nothing is cached, nothing can go stale, and this whole test passes
	// on unfixed code. Assert the precondition so a green run means something.
	{
		gctx := jsc.JSGlobalContextCreate(nil)
		defer if gctx != nil {
			jsc.JSGlobalContextRelease(gctx)
		}
		testing.expect(
			t,
			gctx != nil && jsc.host_calls_active(jsc.JSContextRef(gctx)),
			"private-ABI host-call path inactive — nothing is cached, so this test cannot observe the defect it pins",
		)
	}

	// The thread's pool is shared with every other eval this runner thread has made, so
	// one of its VMs may be near the 200-page retirement; a retirement between the two
	// readings would swap a VM out from under the sum. Retirement is not what this
	// test is about: switch it off for the test's own evals and restore it after.
	pool := thread_vm_pool()
	saved_pages, saved_heap := pool.retire_after_pages, pool.retire_heap_bytes
	pool.retire_after_pages, pool.retire_heap_bytes = 0, 0
	defer pool.retire_after_pages, pool.retire_heap_bytes = saved_pages, saved_heap

	// 12 is comfortably past the 3rd-4th eval where address reuse first bit. The first
	// eval warms the VM (its code cache holds Strong handles of its own), so the
	// reading is taken after it and every later eval must leave the count where it was.
	before: int
	for i in 0 ..< 12 {
		loop := eventloop.init()
		// eval consumes (destroys) the loop on every path; do not destroy it here.
		result := eval(REPEATED_EVAL_SOURCE, "<repeated-eval-test>", &loop, false)
		defer result_destroy(&result)

		testing.expectf(
			t,
			result.status == .Ok,
			"eval #%d did not complete cleanly: status=%v message=%q",
			i,
			result.status,
			result.message,
		)
		testing.expectf(t, result.exit_code == 0, "eval #%d exit code=%d (want 0)", i, result.exit_code)

		if i == 0 {
			before = pool_protected_objects(t, pool)
		}
	}

	after := pool_protected_objects(t, pool)
	testing.expectf(
		t,
		after == before,
		"11 evals left the pool's protected object count at %d, was %d: a context's host natives outlived it",
		after,
		before,
	)
}

// pool_protected_objects sums protectedObjectCount over every VM in `pool`. All of
// them are idle between evals, which is what vm_protect_counts needs; summing spares
// the test from knowing which VM eval picked.
@(private = "file")
pool_protected_objects :: proc(t: ^testing.T, pool: ^VM_Pool, loc := #caller_location) -> int {
	total := 0
	for vm in pool.vms {
		counts, ok := vm_protect_counts(vm)

		if !ok {
			testing.fail_now(t, "JSGetMemoryUsageStatistics has no protected counts", loc)
		}

		total += counts.objects
	}
	return total
}
