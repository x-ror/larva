// Linux-only: on_fresh_thread is (test_helpers_linux_test.odin), and the host-call path
// whose tables this pins is Linux's (pkg/jsc/host_function.odin).
#+build linux
package lava_runtime

import "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import jsc "lava:pkg/jsc"
import eventloop "lava:pkg/runtime/eventloop"

// Closable_Allocator is an arena over a buffer this test owns, which can be closed: from
// then on every call through it is counted and refused, and its memory is poisoned. It
// stands for a per-eval allocator that has died — the per-test tracking allocator over a
// rollback stack in #317's report — with the death made loud instead of a use of
// reclaimed memory that may or may not crash.
@(private = "file")
Closable_Allocator :: struct {
	arena:       mem.Arena,
	buf:         []byte,
	closed:      bool,
	after_close: int,
}

@(private = "file")
closable_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	c := cast(^Closable_Allocator)data

	if sync.atomic_load(&c.closed) {
		sync.atomic_add(&c.after_close, 1)
		return nil, .Out_Of_Memory
	}

	return mem.arena_allocator_proc(&c.arena, mode, size, alignment, old_memory, old_size, loc)
}

// The allocator the body evals under first. File-level because on_fresh_thread's body
// takes no user data; only this test touches it, and only from the thread it starts.
@(private = "file")
g_first_eval_allocator: ^Closable_Allocator

// Host-native tables are thread-lived, so their backing must be bound to an allocator
// that lives as long as the thread (bind_host_tables), never to whatever allocator the
// first eval on the thread ran under. That was #317's first shape: a table bound to a
// per-test allocator, written through after that allocator was reset. The full
// one-thread sweep used to reach it by chance, when two eval call sites happened to
// share a runner thread; this reaches it on purpose.
//
// On a fresh thread, so the tables start unbound, a first eval runs under allocator A,
// which binds them. A is then closed and its memory poisoned. A second eval runs under B,
// and the thread ends as a dispatcher worker's does, tearing the tables down. A table
// that had adopted A would go through A at that teardown, and the test fails on the
// count; one bound to the thread's lifetime never touches A again. Needs no single runner
// thread: the fresh thread is the isolation.
@(test)
host_tables_outlive_the_allocator_of_the_first_eval :: proc(t: ^testing.T) {
	a: Closable_Allocator
	a.buf = make([]byte, 64 * 1024 * 1024, runtime.heap_allocator())
	defer delete(a.buf, runtime.heap_allocator())
	mem.arena_init(&a.arena, a.buf)
	g_first_eval_allocator = &a
	defer g_first_eval_allocator = nil

	on_fresh_thread(t, proc(t: ^testing.T) {
		a := g_first_eval_allocator
		{
			context.allocator = mem.Allocator{closable_proc, a}
			loop := eventloop.init()
			result := eval("globalThis.x = atob('YQ==');", "<host-tables-a>", &loop, false)
			testing.expectf(t, result.status == .Ok, "eval under A: %v %q", result.status, result.message)
			result_destroy(&result)
		}

		// The premise: eval A bound this thread's tables. host_native_create binds them
		// only once jsc.host_function_create succeeds, i.e. with the private-ABI path
		// active (it is off under LAVA_HOSTFN_DISABLE or a failed probe). Off, nothing is
		// bound, nothing can adopt A, and the test would pass with the defect in place.
		// The probe is latched per thread by eval A, so a bare context reads its verdict.
		probe := jsc.JSGlobalContextCreate(nil)
		active := jsc.host_calls_active(cast(jsc.JSContextRef)probe)
		jsc.JSGlobalContextRelease(probe)

		if !testing.expect(
			t,
			active,
			"premise failed: the host-call path is inactive, so eval A bound no host-native tables and this test cannot see the defect",
		) {
			return
		}

		sync.atomic_store(&a.closed, true)
		for &b in a.buf[:a.arena.offset] {
			b = 0xAA
		}

		// B: the heap, as the next eval on a reused thread would have.
		loop := eventloop.init()
		result := eval("globalThis.y = atob('Yg==');", "<host-tables-b>", &loop, false)
		testing.expectf(t, result.status == .Ok, "eval under B: %v %q", result.status, result.message)
		result_destroy(&result)
	})

	testing.expectf(
		t,
		sync.atomic_load(&a.after_close) == 0,
		"%d call(s) went through the first eval's allocator after it died: a thread-lived table adopted it",
		sync.atomic_load(&a.after_close),
	)
}
