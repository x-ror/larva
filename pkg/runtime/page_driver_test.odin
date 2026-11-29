// Linux-only: the heap reading (jsc.heap_size_bytes) resolves a symbol only Linux builds
// look up.
#+build linux
package lava_runtime

import "core:testing"
import "core:time"

// What a driver's polling must not let a page do (page_driver.odin). The rest of the
// driver's steps are pinned through `lava serve` (pkg/adapters).

// Keeps 5k small objects a call, as page_heap_limit_test.odin's grower does a tick.
@(private = "file")
GROWER :: `(() => { const keep = []; return () => {
	for (let i = 0; i < 5000; i++) keep.push({ i, s: 'x' + i });
	return 'ran';
}; })()`

// A page that allocates only inside the function a driver polls is held to its heap limit
// by the call itself: it may never tick, so no tick's check would see it. Bounded, so a
// check that never fires ends the loop — a visible red — rather than growing the process.
@(test)
a_polled_function_is_held_to_the_heap_limit :: proc(t: ^testing.T) {
	pool: VM_Pool
	vm_pool_init(&pool, 1, context.allocator)
	defer vm_pool_destroy(&pool)
	page: Page
	limits := Page_Limits {
		cpu_budget = 30 * time.Second,
		heap_bytes = 4 * 1024 * 1024,
	}

	if !testing.expect(t, page_create(&page, "<polled>", limits = limits, pool = &pool), "page_create failed") {
		result := page_close(&page)
		result_destroy(&result)
		return
	}

	_, ok := page_eval(&page, GROWER)
	testing.expect(t, ok, "the grower did not evaluate")
	calls := 0
	for calls < 40 && !page_is_finished(&page) {
		text, threw := page_call_eval_value(&page)
		testing.expectf(t, page_is_finished(&page) || (text == "ran" && !threw), "call %d: %q threw=%v", calls, text, threw)
		delete(text)
		calls += 1
	}

	testing.expectf(t, page_is_finished(&page), "still alive after %d polls over its heap limit", calls)
	// An ended page has nothing to call.
	text, threw := page_call_eval_value(&page)
	testing.expect_value(t, text, "")
	testing.expect_value(t, threw, true)
	result := page_close(&page)
	testing.expect_value(t, result.kill, Kill_Reason.Heap_Limit)
	result_destroy(&result)
}
