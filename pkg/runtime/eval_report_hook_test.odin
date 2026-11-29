#+build linux, darwin
package lava_runtime

import "core:strings"
import "core:testing"

// Pins eval's `report` hook (runtime.odin, Result_Hook): it fires exactly once per eval,
// with the Result eval returns, and BEFORE its teardown: the page still holds its VM, and
// the loop is not yet destroyed, when it runs. That ordering is the whole point: the
// teardown (page_close's eventloop.close_finish) joins the loop's pool workers, and a
// worker blocked without bound would otherwise hold a top-level throw's report until it
// returned. Lava-only: no oracle has an embedding API to compare against. Scoped
// linux+darwin, where eval links JSC.

@(private = "file")
Seen :: struct {
	page:          ^Page,
	calls:         int,
	status:        Status,
	exit_code:     int,
	message:       string, // cloned: the Result's message belongs to eval's caller
	loop_was_live: bool,
	busy_before:   int, // VMs of the thread's pool in use before eval
	busy:          int, // and as the hook ran
}

@(private = "file")
record_report :: proc(result: Result, user_data: rawptr) {
	seen := cast(^Seen)user_data
	seen.calls += 1
	seen.status = result.status
	seen.exit_code = result.exit_code
	delete(seen.message)
	seen.message = strings.clone(result.message)
	seen.busy, _, _ = vm_pool_stats(thread_vm_pool())
	seen.loop_was_live = seen.page != nil && seen.page.loop != nil && !seen.page.loop.destroyed
}

@(private = "file")
eval_reported :: proc(t: ^testing.T, src: string, echo: bool, seen: ^Seen) -> Result {
	seen.busy_before, _, _ = vm_pool_stats(thread_vm_pool())
	return eval(src, "<report-hook-test>", .Virtual, echo, nil, nil, record_report, seen)
}

// page_reported runs `src` by eval's three steps, so that the hook can be given the page:
// eval keeps its own to itself.
@(private = "file")
page_reported :: proc(src: string, seen: ^Seen) -> Result {
	page: Page
	seen.page = &page
	defer seen.page = nil

	if page_open(&page, src, "<report-hook-test>", {clock = .Virtual}) {
		for {
			if alive, _ := page_tick(&page); !alive {
				break
			}
		}
	}

	return page_close(&page, report = record_report, report_data = seen)
}

// expect_vm_held: eval's page is out of the test's reach, its VM is not — page_close gives
// it back to the thread's pool in the teardown the report must come before.
@(private = "file")
expect_vm_held :: proc(t: ^testing.T, seen: Seen, loc := #caller_location) {
	testing.expectf(
		t,
		seen.busy == seen.busy_before + 1,
		"eval reported after its teardown: %d VMs busy in the hook, %d before eval",
		seen.busy,
		seen.busy_before,
		loc = loc,
	)
}

// The hook runs before page_close tears the loop down, whether the script threw or not.
@(test)
page_close_reports_before_the_loop_goes :: proc(t: ^testing.T) {
	for src in ([]string{"setTimeout(() => {}, 0); throw new Error('early')", "setTimeout(() => {}, 0);"}) {
		seen: Seen
		defer delete(seen.message)
		result := page_reported(src, &seen)
		defer result_destroy(&result)
		testing.expect_value(t, seen.calls, 1)
		testing.expectf(t, seen.loop_was_live, "%q: the report hook ran after the loop was destroyed", src)
	}
}

@(test)
eval_reports_a_top_level_throw_before_teardown :: proc(t: ^testing.T) {
	seen: Seen
	defer delete(seen.message)
	result := eval_reported(t, "setTimeout(() => {}, 0); throw new Error('reported-early')", false, &seen)
	defer result_destroy(&result)
	testing.expect_value(t, seen.calls, 1)
	testing.expect_value(t, seen.status, Status.Execution_Error)
	testing.expect_value(t, seen.exit_code, 1)
	testing.expect_value(t, seen.message, "Error: reported-early")
	expect_vm_held(t, seen)
	testing.expect_value(t, result.message, seen.message)
}

@(test)
eval_reports_an_echoed_result_once_before_teardown :: proc(t: ^testing.T) {
	seen: Seen
	defer delete(seen.message)
	result := eval_reported(t, "setTimeout(() => {}, 0); 6 * 7", true, &seen)
	defer result_destroy(&result)
	testing.expect_value(t, seen.calls, 1)
	testing.expect_value(t, seen.status, Status.Ok)
	testing.expect_value(t, seen.message, "42")
	expect_vm_held(t, seen)
}

// A pre-flight rejection returns before any context or teardown exists; it is still
// reported, so a CLI that prints only through the hook prints it too.
@(test)
eval_reports_a_preflight_rejection :: proc(t: ^testing.T) {
	seen: Seen
	defer delete(seen.message)
	result := eval_reported(t, "", false, &seen)
	defer result_destroy(&result)
	testing.expect_value(t, seen.calls, 1)
	testing.expect_value(t, seen.status, Status.Invalid_Input)
	testing.expect_value(t, seen.exit_code, 2)
}
