#+build linux
package main

import "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import lava "lava:pkg/runtime"
import eventloop "lava:pkg/runtime/eventloop"

// A page's fetch() request (pkg/runtime/fetch.odin's Fetch_Request) is made inside a
// `proc "c"` native, whose ambient allocator is runtime.default_context()'s heap, and is
// freed from one of two places: pkg/http's on_done on the loop thread (the eval's own
// context), or inside the cancel handle's `proc "c"` call (the heap again) when the page
// aborts. Either way it must come from, and go back to, the allocator the runtime was
// handed (CLAUDE.md §4), so a leaked request shows up in an embedder's tracking
// allocator. This replaces fetch_dns_alloc_test, whose DNS job went with fetch's own
// transport (pkg/http's DNS jobs are its own, on the heap).
//
// LAVA-ONLY: an allocator choice has no Web-visible effect. Port 1 on loopback refuses
// the connection, so the first fetch fails on its own without a server; the second is
// aborted while its transfer is still starting.

@(private = "file")
Counting_Allocator :: struct {
	backing: mem.Allocator,
	made:    int, // atomic: allocations fetch_request_cb made
}

@(private = "file")
counting_allocator_proc :: proc(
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
	w := cast(^Counting_Allocator)data

	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == "fetch_request_cb" {
		sync.atomic_add(&w.made, 1)
	}

	return w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
eval_fetch_requests_free_through_the_runtime_allocator :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	counting := Counting_Allocator {
		backing = mem.tracking_allocator(&track),
	}
	context.allocator = mem.Allocator{counting_allocator_proc, &counting}

	loop := eventloop.init()
	src := `fetch('http://127.0.0.1:1/').then(() => {}, () => {});
const ac = new AbortController();
fetch('http://127.0.0.1:1/aborted', { signal: ac.signal }).catch(() => {});
ac.abort();`
	result := lava.eval(src, "<fetch-alloc-test>", &loop, false)
	testing.expectf(t, result.status == .Ok, "eval: %v %s", result.status, result.message)
	lava.result_destroy(&result)

	left := 0
	for _, entry in track.allocation_map {
		if entry.location.procedure == "fetch_request_cb" {
			left += 1
		}
	}

	// Both requests came from the runtime's allocator, or the leak check below proves
	// nothing.
	made := sync.atomic_load(&counting.made)
	testing.expectf(t, made == 2, "fetch_request_cb made %d request(s) from the runtime allocator, want 2", made)
	testing.expectf(t, left == 0, "%d fetch request(s) never went back to the runtime allocator", left)
	testing.expectf(t, len(track.bad_free_array) == 0, "recorded %d bad free(s)", len(track.bad_free_array))
}
