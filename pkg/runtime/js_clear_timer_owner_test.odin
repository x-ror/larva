#+build linux, darwin
package lava_runtime

import "core:testing"
import "core:time"
import eventloop "lava:pkg/eventloop"
import jsc "lava:pkg/jsc"

// Page JS cannot cancel a runtime-internal handle by guessing its id (#92). Handle ids
// come from one per-loop counter shared by the JS timer globals and the runtime's own
// timers (net's TLS-handshake and drain timers, pkg/http's transfer deadline), and
// the clear globals used to pass any id straight to eventloop.clear_timeout, which runs
// the handle's dispose — for a pkg/http transfer that finishes the transfer as
// .Cancelled. Node cannot express this (no internal timer is reachable by id there), so
// the test plants native handles on the loop itself: a timeout and an immediate armed
// before the script, then a script that clears every id from 1 to well past the newest
// one through the clear globals. Both native handles must still fire, and their
// dispose must not run: they fired, so nothing owes them a release.
//
// clearTimeout and clearInterval share one owner-checked cancel (clear_timer_owned_id),
// which also reaches immediates.

@(private = "file")
Native_Handle :: struct {
	fired:    int,
	disposed: int,
}

@(private = "file")
native_handle_fire :: proc(loop: ^eventloop.Loop, user_data: rawptr) {
	(cast(^Native_Handle)user_data).fired += 1
}

@(private = "file")
native_handle_dispose :: proc(user_data: rawptr) {
	(cast(^Native_Handle)user_data).disposed += 1
}

// The script's first timer id is newer than both native handles; clearing to 100 past
// it covers them whatever the loop numbered them. A JS timer that survived the sweep
// would throw, so the script also pins that its own handles are still clearable.
@(private = "file")
CLEAR_EVERY_ID_SCRIPT :: `
'use strict';
let ran = false;
const fresh = setTimeout(() => { ran = true; }, 0);
for (let i = 1; i < fresh + 100; i++) {
  clearTimeout(i);
  clearInterval(i);
}
setTimeout(() => { if (ran) throw new Error('a JS timer survived clearTimeout of its own id'); }, 5);
`

@(test)
js_clear_globals_cannot_cancel_native_handles :: proc(t: ^testing.T) {
	page: Page

	if !page_create(&page, "<js-clear-timer-owner>", {clock = .Virtual}) {
		testing.fail_now(t, "page_create refused the page")
	}

	timeout, immediate: Native_Handle
	eventloop.set_timeout(page.loop, native_handle_fire, 10, &timeout, native_handle_dispose)
	eventloop.set_immediate(page.loop, native_handle_fire, &immediate, native_handle_dispose)

	if page_run_script(&page, CLEAR_EVERY_ID_SCRIPT, "<js-clear-timer-owner>") {
		for {
			if alive, _ := page_tick(&page); !alive {
				break
			}
		}
	}

	result := page_close(&page)
	defer result_destroy(&result)

	testing.expectf(t, result.status == .Ok, "page: status=%v message=%q", result.status, result.message)
	testing.expectf(t, timeout.fired == 1 && timeout.disposed == 0, "native timeout: %v", timeout)
	testing.expectf(t, immediate.fired == 1 && immediate.disposed == 0, "native immediate: %v", immediate)
}

// The deviation clear_timeout_web_cb declares: an id of 2^31 or more cannot be
// cleared, because the WebIDL `long` that names it wraps to a negative number first;
// Chrome's own ids never get that far. Lava-only: no oracle issues such an id. The loop's counter starts at 2^31,
// and the report says whether the timer's id is really that high, so a change in how
// ids are handed out cannot make the case pass on a small one.
@(private = "file")
HIGH_ID_SCRIPT :: `
'use strict';
let fired = false;
const id = setTimeout(() => { fired = true; }, 1);
clearTimeout(id);
setTimeout(() => { globalThis.report = (id >= 2147483648) + ':' + (fired ? 'fired' : 'cancelled'); }, 20);
`

@(test)
js_clear_globals_on_web_cannot_name_an_id_past_2_31 :: proc(t: ^testing.T) {
	web, web_allocated := clear_id_forms_report(t, HIGH_ID_SCRIPT, first_id = 2147483648)
	defer if web_allocated {
		delete(web)
	}

	testing.expect_value(t, web, "true:fired")
}

// clear_id_forms_report runs `script` on a page until its loop idles and
// returns the page's `report` global ("" when the page never set it); `allocated` says
// the caller owns the string, as for lava.value_to_string. `first_id`, when set, is
// where the loop's handle ids start.
@(private = "file")
clear_id_forms_report :: proc(
	t: ^testing.T,
	script: string,
	first_id: eventloop.Timer_ID = 0,
) -> (
	report: string,
	allocated: bool,
) {
	page: Page

	if !page_create(&page, "<js-clear-id-forms>", {clock = .Real_Time}, limits = {cpu_budget = 30 * time.Second}) {
		testing.fail_now(t, "page_create refused the page")
	}

	if first_id != 0 {
		page.loop.next_timer_id = first_id
	}

	if page_run_script(&page, script, "<js-clear-id-forms>") {
		for {
			if alive, _ := page_tick(&page); !alive {
				break
			}
		}
	}

	v, ok := page_eval(&page, `typeof report === 'string' ? report : ''`)

	if ok {
		report, allocated = value_to_string(cast(jsc.JSContextRef)page.ctx, v)
	}

	result := page_close(&page)
	result_destroy(&result)
	return
}
