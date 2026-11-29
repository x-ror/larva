package eventloop

import "core:mem"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// HANG_BOUND is the in-test fail timeout (testing.set_fail_timeout) of every test here
// whose failure mode is "never returns": a loop parked in a blocking poll that nothing
// wakes, or a driver that spins. Without it a regression shows up as a nameless CI job
// timeout minutes later instead of a red test. Measured: the slowest of these tests
// takes 21 ms (async_handoff_runs_posted_callback, max of 5 runs of the package, one
// runner thread, taskset -c 0-3); 2 s is about 100x that, room for a loaded 4-core CI
// runner, and still cuts a hang short. On timeout the runner cancels the test's thread
// and reports "Test timed out after … (timeout setpoint: 2s)".
HANG_BOUND :: 2 * time.Second

Recorder :: struct {
	events:        [dynamic]int,
	interval_id:   Timer_ID,
	dispose_count: int,
}

// count_dispose is a Dispose hook: the loop calls it for a handle it drops
// without (re-)firing, mirroring how the JS bridge frees a cleared timer's
// binding. It must run exactly once per cancelled handle and never for one that
// fired and "freed itself" (a double-free in the real bridge).
count_dispose :: proc(user_data: rawptr) {
	rec := cast(^Recorder)user_data
	rec.dispose_count += 1
}

record :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
}

record_2 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 2)
}

record_3 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 3)
}

record_and_schedule_timer :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	set_timeout(loop, record_3, 0, user_data)
}

record_interval_and_clear_after_two_ticks :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)

	if len(rec.events) == 2 {
		clear_interval(loop, rec.interval_id)
	}
}

expect_events :: proc(t: ^testing.T, actual: []int, expected: []int) {
	if !testing.expect_value(t, len(actual), len(expected)) {
		return
	}

	for value, i in actual {
		testing.expect_value(t, value, expected[i])
	}
}

@(test)
immediates_run_after_due_timers :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_immediate(&loop, record_2, &rec)
	set_timeout(&loop, record, 0, &rec)

	testing.expect(t, run_once(&loop))
	expect_events(t, rec.events[:], []int{1, 2})
}

@(test)
cleared_immediate_does_not_run :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_immediate(&loop, record, &rec)
	testing.expect(t, clear_immediate(&loop, id))
	testing.expect(t, !run_until_idle(&loop))
	testing.expect_value(t, len(rec.events), 0)
}

@(test)
interval_repeats_until_cleared :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	rec.interval_id = set_interval(&loop, record_interval_and_clear_after_two_ticks, 5, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 1})
	testing.expect_value(t, pending_count(&loop), 0)
	testing.expect_value(t, now(&loop), u64(10))
}

@(test)
timers_are_ordered_by_due_time_then_insertion :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_3, 20, &rec)
	set_timeout(&loop, record, 10, &rec)
	set_timeout(&loop, record_2, 10, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 2, 3})
	testing.expect_value(t, now(&loop), u64(20))
}

// --- Dispose-hook (binding cleanup) regression: clearing a timer/immediate must
// release its binding exactly once, and a normally-fired one-shot must not be
// disposed (that path frees its own binding — a double-free in the real bridge).

@(test)
cleared_timeout_disposes_binding :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_timeout(&loop, record, 5, &rec, count_dispose)
	testing.expect(t, clear_timeout(&loop, id))
	testing.expect(t, !clear_timeout(&loop, id))
	// No other pending work: run_until_idle must not even tick. The binding is
	// freed eagerly at clear, not lazily on a later tick that may never come.
	testing.expect(t, !run_until_idle(&loop))
	testing.expect_value(t, len(rec.events), 0)
	testing.expect_value(t, rec.dispose_count, 1)
}

@(test)
fired_timeout_is_not_disposed :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record, 0, &rec, count_dispose)
	testing.expect(t, run_until_idle(&loop))
	testing.expect_value(t, len(rec.events), 1)
	// A one-shot that fired freed itself; the loop must not also dispose it.
	testing.expect_value(t, rec.dispose_count, 0)
}

@(test)
cleared_immediate_disposes_binding :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_immediate(&loop, record, &rec, count_dispose)
	testing.expect(t, clear_immediate(&loop, id))
	testing.expect(t, !run_until_idle(&loop))
	testing.expect_value(t, len(rec.events), 0)
	testing.expect_value(t, rec.dispose_count, 1)
}

@(test)
cleared_pending_interval_disposes_binding :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_interval(&loop, record, 5, &rec, count_dispose)
	// Cleared before it ever fires: its binding must still be released.
	testing.expect(t, clear_interval(&loop, id))
	testing.expect(t, !run_until_idle(&loop))
	testing.expect_value(t, len(rec.events), 0)
	testing.expect_value(t, rec.dispose_count, 1)
}

@(test)
interval_cleared_from_own_callback_disposes_binding :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	// Fires twice, then clears itself: it fired (so it was not freed on fire,
	// unlike a one-shot) and is not re-armed, so it is disposed exactly once.
	rec.interval_id = set_interval(&loop, record_interval_and_clear_after_two_ticks, 5, &rec, count_dispose)
	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 1})
	testing.expect_value(t, rec.dispose_count, 1)
	testing.expect_value(t, pending_count(&loop), 0)
}

@(test)
timer_scheduled_by_timer_waits_for_next_turn :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_and_schedule_timer, 0, &rec)

	testing.expect(t, run_once(&loop))
	expect_events(t, rec.events[:], []int{1})
	testing.expect_value(t, pending_count(&loop), 1)

	testing.expect(t, run_next(&loop))
	expect_events(t, rec.events[:], []int{1, 3})
	testing.expect_value(t, pending_count(&loop), 0)
}

// The timer tests below pin the HTML event loop as Chrome runs it, not node's phases:
// a timer whose deadline has passed is QUEUED, as a task, the moment the loop next looks
// for a task to run, and queued tasks run in the order they were queued. A 0 ms timer is
// queued when it is created. Each rule was recorded in Chrome 158 (tests/web/cases,
// real time); the virtual clock here moves only through advance_time, which stands in
// for a callback that spins on the wall clock.

// spin_400_then_zero_timer is A of the A,C,B case below: it burns 400 ms, past B's
// deadline, then creates a 0 ms timer C.
spin_400_then_zero_timer :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	advance_time(loop, 400)
	set_timeout(loop, record_3, 0, user_data)
}

// A 0 ms timer created while another timer's callback runs fires BEFORE an older timer
// that fell due during that callback: C is queued when it is created, B only when the
// loop next looks for a task, after A returns. Chrome 158 printed A,C,B (a web case since
// removed: timers-ready-order fails under the same mutants); ordering by deadline gave A,B,C.
@(test)
zero_delay_timer_runs_before_a_timer_that_fell_due_during_its_creator :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, spin_400_then_zero_timer, 10, &rec)
	set_timeout(&loop, record_2, 210, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 3, 2})
	testing.expect_value(t, pending_count(&loop), 0)
}

// spin_100_then_zero_timer is X of timers-ready-order: it burns 100 ms, past T's
// deadline, then creates a 0 ms timer Z.
spin_100_then_zero_timer :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	advance_time(loop, 100)
	set_timeout(loop, record_3, 0, user_data)
}

// record_2_then_zero_timer is Y of timers-ready-order: it creates a 0 ms timer W.
record_2_then_zero_timer :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 2)
	set_timeout(loop, record_5, 0, user_data)
}

// A timer found due between two tasks is queued right there, behind what is already
// queued and ahead of what the next task queues. T (10 ms) falls due while X spins; X
// queues Z, the loop then queues T, and Y queues W: Chrome prints X,Y,Z,T,W
// (tests/web/cases/timers-ready-order). Looking for due timers only once per turn put
// T behind W; ordering them by deadline put T ahead of Z.
@(test)
due_timer_is_queued_between_tasks :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_4, 10, &rec)
	set_timeout(&loop, spin_100_then_zero_timer, 0, &rec)
	set_timeout(&loop, record_2_then_zero_timer, 0, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 2, 3, 4, 5})
	testing.expect_value(t, pending_count(&loop), 0)
}

// record_fire_time_overrun_700 is an interval callback that records the clock it fired
// at; its first fire burns 700 ms (three and a half 200 ms periods), its third clears it.
record_fire_time_overrun_700 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, int(now(loop)))

	if len(rec.events) == 1 {
		advance_time(loop, 700)
	}

	if len(rec.events) == 3 {
		clear_interval(loop, rec.interval_id)
	}
}

// An interval stays on its schedule grid: before each callback it re-arms for the first
// multiple of its period after the scheduled time that is still ahead of the clock. A
// 200 ms interval whose first fire (200) runs 700 ms fires once more at once (900, the
// 400 beat it missed), skips 600 and 800, and is back on the grid at 1000. Chrome prints
// I1,I2,S0,I3,S1 for sentinels at 950 and 1050 (tests/web/cases/timers-interval-overrun).
// Re-arming from the clock before the callback (node, #99) gives 200,900,1100; from the
// clock after it 200,1100,1300; catching up every missed beat 200,900,900.
@(test)
interval_rearms_on_its_schedule_grid :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	rec.interval_id = set_interval(&loop, record_fire_time_overrun_700, 200, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{200, 900, 1000})
	testing.expect_value(t, pending_count(&loop), 0)
}

// record_interval_zero_timer_first_fire is a 0 ms interval's callback: its first fire
// creates a 0 ms timer (3); its third clears the interval.
record_interval_zero_timer_first_fire :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	fires := 0

	for e in rec.events {
		if e == 1 {
			fires += 1
		}
	}

	if fires == 1 {
		set_timeout(loop, record_3, 0, user_data)
	}

	if fires == 3 {
		clear_interval(loop, rec.interval_id)
	}
}

// An interval re-arms BEFORE its callback runs, so its next fire is queued ahead of
// anything the callback queues: a 0 ms interval whose first fire creates a 0 ms timer Z
// prints I1,I2,Z,I3 in Chrome (recorded with a MessageChannel-started probe, Chrome 158).
// Re-arming after the callback gave I1,Z,I2,I3.
@(test)
interval_rearms_before_its_callback :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	rec.interval_id = set_interval(&loop, record_interval_zero_timer_first_fire, 0, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1, 1, 3, 1})
	testing.expect_value(t, pending_count(&loop), 0)
}

// record_fire_time_and_chain_zero_timer records the clock it fired at and, ten times
// over, creates a 0 ms timer running itself: each one is a level deeper.
record_fire_time_and_chain_zero_timer :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, int(now(loop)))

	if len(rec.events) < 10 {
		set_timeout(loop, record_fire_time_and_chain_zero_timer, 0, user_data)
	}
}

// The HTML timer nesting clamp: a timer created by a timer task whose nesting level is
// past 5 waits at least 4 ms. A chain of 0 ms timers started outside any timer runs
// its first six at once and every later one 4 ms apart, as Chrome does (the 7th of a
// chain started from a MessageChannel task waits 4 ms; recorded in
// tests/web/cases/timers-nesting-clamp by order instead of by clock).
@(test)
nested_timeouts_clamp_to_4ms_past_level_5 :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_fire_time_and_chain_zero_timer, 0, &rec)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{0, 0, 0, 0, 0, 0, 4, 8, 12, 16})
	testing.expect_value(t, pending_count(&loop), 0)
}

// record_fire_time_clear_at_10 is an interval callback that records the clock it fired
// at and clears the interval on its tenth fire.
record_fire_time_clear_at_10 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, int(now(loop)))

	if len(rec.events) == 10 {
		clear_interval(loop, rec.interval_id)
	}
}

// Each fire of an interval is one nesting level deeper than the last, so an interval
// under 4 ms is clamped to 4 ms from its 7th fire on and stays there: a 0 ms interval
// fires six times at once, a 1 ms one six times 1 ms apart, then both every 4 ms
// (Chrome 158, probed in real time; tests/web/cases/timers-interval-nesting-clamp pins
// the 4 ms side).
@(test)
nested_intervals_clamp_to_4ms_past_level_5 :: proc(t: ^testing.T) {
	{
		loop: Loop
		init(&loop)
		defer destroy(&loop)

		rec := Recorder{}
		defer delete(rec.events)

		rec.interval_id = set_interval(&loop, record_fire_time_clear_at_10, 0, &rec)

		testing.expect(t, run_until_idle(&loop))
		expect_events(t, rec.events[:], []int{0, 0, 0, 0, 0, 0, 4, 8, 12, 16})
	}

	{
		loop: Loop
		init(&loop)
		defer destroy(&loop)

		rec := Recorder{}
		defer delete(rec.events)

		rec.interval_id = set_interval(&loop, record_fire_time_clear_at_10, 1, &rec)

		testing.expect(t, run_until_idle(&loop))
		expect_events(t, rec.events[:], []int{1, 2, 3, 4, 5, 6, 10, 14, 18, 22})
	}
}

// Rearming_Dispose is the binding of a timer whose dispose re-enters the loop and arms
// 64 timers of `delay` ms, with an allocation between each so the containers they grow
// cannot grow in place: whatever clear_timeout still held into the heap or the ready
// queue across the dispose now points at freed or reshuffled memory. `kept` holds those
// allocations until the test frees them.
Rearming_Dispose :: struct {
	loop:     ^Loop,
	delay:    u64,
	fires:    int,
	disposed: int,
	kept:     [dynamic]^int,
}

rearming_dispose_fire :: proc(loop: ^Loop, user_data: rawptr) {
	(cast(^Rearming_Dispose)user_data).fires += 1
}

rearming_dispose_noop :: proc(loop: ^Loop, user_data: rawptr) {}

rearming_dispose :: proc(user_data: rawptr) {
	r := cast(^Rearming_Dispose)user_data
	r.disposed += 1

	for _ in 0 ..< 64 {
		set_timeout(r.loop, rearming_dispose_noop, r.delay)
		append(&r.kept, new(int))
	}
}

// A cleared timer stays cleared when its dispose arms more timers: clear_timeout takes
// it out (or marks it) BEFORE the dispose runs, as it does for an immediate. Marked
// after, through a pointer into the ready queue taken before the dispose, the write
// landed in the queue's old buffer once the dispose grew it, and the cleared timer still
// fired on the binding its dispose had released; removed after, by a heap slot read
// before, it removed whichever timer the dispose had sifted into that slot. Both shapes:
// a queued 0 ms timer and a 10 ms one waiting in the heap.
@(test)
cleared_timer_stays_cleared_when_its_dispose_arms_timers :: proc(t: ^testing.T) {
	for delay in ([2]u64{0, 10}) {
		loop: Loop
		init(&loop)
		r := Rearming_Dispose {
			loop  = &loop,
			delay = delay == 0 ? 0 : 1,
		}
		id := set_timeout(&loop, rearming_dispose_fire, delay, &r, rearming_dispose)
		testing.expect(t, clear_timeout(&loop, id))
		testing.expect(t, !timer_is_live(&loop, id), "the cleared timer is still live")
		run_until_idle(&loop)
		testing.expectf(t, r.fires == 0 && r.disposed == 1, "delay %d: fires=%d disposed=%d", delay, r.fires, r.disposed)
		testing.expect_value(t, active_timer_count(&loop), 0)
		destroy(&loop)
		for p in r.kept {
			free(p)
		}
		delete(r.kept)
	}
}

// record_and_rearm_debounced clears and re-arms the 0 ms timer in rec.interval_id 1000
// times in one task, a debounce written as clearTimeout(t); t = setTimeout(f, 0), then
// records how many queued timers ready_index holds — read inside the task, before the
// timers phase drops the tombstones off the front of the queue.
record_and_rearm_debounced :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data

	for _ in 0 ..< 1000 {
		clear_timeout(loop, rec.interval_id)
		rec.interval_id = set_timeout(loop, record_3, 0, user_data)
	}

	append(&rec.events, len(loop.ready_index))
}

// Clearing a queued timer drops it from ready_index at once, so the index holds only the
// live queued timers and a clear never scans the queue's tombstones: a debounce that
// clears and re-arms a 0 ms timer 1000 times leaves one live entry indexed (not 1000),
// and only that one fires.
@(test)
ready_index_holds_only_live_queued_timers :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_and_rearm_debounced, 0, &rec)
	run_until_idle(&loop)
	expect_events(t, rec.events[:], []int{1, 3})
	testing.expect_value(t, len(loop.ready_index), 0)
}

record_4 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 4)
}

record_5 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 5)
}

record_6 :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 6)
}

// record_yield_and_queue_all is t1 of the suspended-turn test: it asks the timers
// phase to yield, as page_checkpoint does once a page's CPU quantum is spent, and
// queues one of everything a later phase or turn would run: an immediate (4), a 0 ms
// timer (5) and a cross-thread completion (6).
record_yield_and_queue_all :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	loop.yield_requested = true
	set_immediate(loop, record_4, user_data)
	set_timeout(loop, record_5, 0, user_data)
	async_begin(loop)
	post_async(loop, record_6, user_data)
}

// record_and_yield is a timer callback that spends the quantum and nothing else.
record_and_yield :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	loop.yield_requested = true
}

// A yield suspends the WHOLE turn between two due timers (#35): no later phase, no
// cross-thread completion and no new turn runs until the timers phase resumes, and the
// resumed phase keeps the suspended one's sequence limit. Three timers due at 10; t1
// yields after queueing an immediate (4), a 0 ms timer (5) and a completion (6). The
// unsliced turn runs t1,t2,t3 then the completion and immediate, and the 0 ms timer next
// turn; the slice must not change that.
//   - breaking out of the phase instead runs the immediate (and 6) before t2;
//   - recomputing the sequence limit on resume runs the 0 ms timer (5) inside it;
//   - running drain_async on resume runs the completion (6) between t1 and t2.
@(test)
suspended_timers_phase_resumes_the_same_turn :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_yield_and_queue_all, 10, &rec)
	set_timeout(&loop, record_2, 10, &rec)
	set_timeout(&loop, record_3, 10, &rec)

	// The first slice fires t1, then suspends with t2 and t3 due.
	testing.expect(t, run_next(&loop))
	expect_events(t, rec.events[:], []int{1})
	testing.expect(t, loop.resume_timers)

	// The resumed slice finishes the turn: t2, t3, then the poll-time completion and
	// the immediate — but not the 0 ms timer t1 created. run_next, not run_once: on a
	// loop that ran everything in the first slice (the bug), run_once would block in
	// poll(-1) on the last step.
	testing.expect(t, run_next(&loop))
	expect_events(t, rec.events[:], []int{1, 2, 3, 6, 4})
	testing.expect(t, !loop.resume_timers)

	testing.expect(t, run_next(&loop))
	expect_events(t, rec.events[:], []int{1, 2, 3, 6, 4, 5})
	testing.expect_value(t, pending_count(&loop), 0)
}

// A suspended turn whose remaining due timers are all unreffed is still pending work:
// they are due, so node fires them this turn whatever their ref state. Without the
// resume counting in pending_count, the driver reads the loop as idle mid-turn and a
// page runner closes the page with them unrun.
@(test)
suspended_turn_with_only_unreffed_timers_left_is_not_idle :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_and_yield, 10, &rec)
	timer_unref(&loop, set_timeout(&loop, record_2, 10, &rec))
	timer_unref(&loop, set_timeout(&loop, record_3, 10, &rec))

	testing.expect(t, run_next(&loop))
	expect_events(t, rec.events[:], []int{1})
	testing.expect_value(t, pending_count(&loop), 1)

	run_until_idle(&loop)
	expect_events(t, rec.events[:], []int{1, 2, 3})
	testing.expect_value(t, pending_count(&loop), 0)
}

// A pending resume is always consumed by the next tick, even when every timer it was
// suspended for has since been cleared (an embedder's clear_timeout between slices):
// pending_count counts it, so run_next must run the tick that clears it and
// wait_hint_ms must not let a multi-loop driver sleep on it. Otherwise a page would
// read as alive forever while no tick ever made progress.
@(test)
suspended_turn_is_resumed_after_its_due_timers_are_cleared :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record_and_yield, 10, &rec)
	t2 := set_timeout(&loop, record_2, 10, &rec)
	timer_unref(&loop, t2)

	testing.expect(t, run_next(&loop))
	testing.expect(t, loop.resume_timers)
	clear_timeout(&loop, t2)
	testing.expect_value(t, wait_hint_ms(&loop), 0)

	run_next(&loop)
	testing.expect(t, !loop.resume_timers)
	testing.expect_value(t, pending_count(&loop), 0)
	expect_events(t, rec.events[:], []int{1})
}

@(test)
unreffed_timer_does_not_keep_loop_alive :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_timeout(&loop, record, 100, &rec)
	timer_unref(&loop, id)

	// Loop should be considered idle because the only timer is unreffed
	testing.expect_value(t, pending_count(&loop), 0)
	testing.expect(t, !has_pending_work(&loop))
}

@(test)
refd_timer_keeps_loop_alive :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	id := set_timeout(&loop, record, 100, &rec)
	timer_unref(&loop, id)
	timer_ref(&loop, id)

	testing.expect_value(t, pending_count(&loop), 1)
	testing.expect(t, has_pending_work(&loop))
}

// --- Cross-thread async-completion handoff (the primitive async DNS uses) ---
// post_async must wake a loop parked in a blocking platform_poll from another thread:
// it is the primitive every background-worker feature (async DNS, thread-pool offload)
// relies on, and it regressed silently before #74 because nothing exercised it (a
// worker would write the wakeup fd but the poll never woke). The tests below park the
// loop with no timer, so only the wakeup can end the poll; a broken one hangs them,
// which HANG_BOUND turns into a failure.

Async_Arg :: struct {
	loop: ^Loop,
	rec:  ^Recorder,
}

// async_worker runs off-loop, then posts a completion back to the loop. post_async
// is the only loop call allowed from another thread.
async_worker :: proc(data: rawptr) {
	arg := cast(^Async_Arg)data
	// Stands in for off-loop work, so the loop is idle and blocked when the post lands.
	time.sleep(20 * time.Millisecond)
	post_async(arg.loop, record, arg.rec)
}

@(test)
async_handoff_runs_posted_callback :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)
	arg := Async_Arg {
		loop = &loop,
		rec  = &rec,
	}

	// One off-loop op in flight keeps the loop alive and parked in poll until the
	// worker posts its completion via the wakeup.
	async_begin(&loop)
	testing.expect_value(t, pending_count(&loop), 1)
	thread.create_and_start_with_data(&arg, async_worker, context, .Normal, true)

	testing.expect(t, run_until_idle(&loop))
	expect_events(t, rec.events[:], []int{1}) // posted callback ran on the loop thread
	testing.expect_value(t, loop.active_async, 0)
	testing.expect_value(t, pending_count(&loop), 0)
}

// The same stale-wakeup hazard, but through run_until_idle — the driver the tests
// themselves use, and the one #113 did not reach. `run()` exits solely on
// !has_pending_work; run_until_idle used to exit on ONE no-progress tick, so a
// surplus wakeup byte ended the drive with an off-loop completion still in flight
// and returned the `did_work` an earlier tick had latched. That read as success,
// which is why it survived: CI saw 2-of-3 completions with active_async == 1 and
// no failure on the run_until_idle assertion itself.
//
// This is the sibling test below with `run` swapped for `run_until_idle`, and that
// is the whole point — the hazard already had a test, on the other driver only.
//
// NO TIMER, deliberately. A pending timer gives platform_poll a positive timeout,
// and a positive-timeout poll counts as progress on its own (see run_once), so the
// no-progress tick never happens and the bug hides. It takes the blocking poll —
// timeout -1 — which means the only thing that may complete the async is an
// off-loop thread. A first version of this test used a timer to avoid the thread,
// passed, and passed just as well with the fix reverted.
@(test)
run_until_idle_waits_out_a_stale_wakeup :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)
	arg := Async_Arg {
		loop = &loop,
		rec  = &rec,
	}

	async_begin(&loop)
	// The surplus byte, published before the drive starts: exactly what a
	// completion drained one tick before its wakeup byte leaves behind.
	wakeup(&loop)
	thread.create_and_start_with_data(&arg, async_worker, context, .Normal, true)

	testing.expect(t, run_until_idle(&loop))

	// The completion ran, so the drive did not stop at the no-progress tick.
	expect_events(t, rec.events[:], []int{1})
	testing.expect_value(t, loop.active_async, 0)
	testing.expect_value(t, pending_count(&loop), 0)
}

@(test)
run_ignores_stale_wakeup_while_async_is_active :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)
	arg := Async_Arg {
		loop = &loop,
		rec  = &rec,
	}

	async_begin(&loop)
	wakeup(&loop)
	thread.create_and_start_with_data(&arg, async_worker, context, .Normal, true)

	run(&loop)

	expect_events(t, rec.events[:], []int{1})
	testing.expect_value(t, loop.active_async, 0)
	testing.expect_value(t, pending_count(&loop), 0)
}

// --- Thread pool ---

Pool_Test_Job :: struct {
	rec:      ^Recorder,
	computed: int, // a worker writes this off-loop; the loop-thread done reads it back
}

// pool_test_work runs OFF the loop thread: a small sleep, then a write into the job.
// It must not touch the loop — post_async publishes the write when it hands back.
pool_test_work :: proc(user_data: rawptr) {
	job := cast(^Pool_Test_Job)user_data
	// Stands in for the work itself; nothing waits on it.
	time.sleep(5 * time.Millisecond)
	job.computed = 42
}

// pool_test_done runs ON the loop thread and records the off-loop result.
pool_test_done :: proc(loop: ^Loop, user_data: rawptr) {
	job := cast(^Pool_Test_Job)user_data

	if job.rec != nil {
		append(&job.rec.events, job.computed)
	}
}

@(test)
threadpool_runs_work_offloop_and_completes_on_loop :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	jobs: [3]Pool_Test_Job
	for i in 0 ..< len(jobs) {
		jobs[i] = Pool_Test_Job {
			rec = &rec,
		}
		testing.expect(t, pool_submit(&loop, pool_test_work, pool_test_done, &jobs[i]))
	}
	// Each submit pins the loop alive (active_async) until its completion posts.
	testing.expect_value(t, pending_count(&loop), 3)

	testing.expect(t, run_until_idle(&loop))
	// All three completions ran on the loop thread, each recording the off-loop result.
	expect_events(t, rec.events[:], []int{42, 42, 42})
	testing.expect_value(t, loop.active_async, 0)
	testing.expect_value(t, pending_count(&loop), 0)
}

Pool_Dispose_Job :: struct {
	disposed: ^int,
}

pool_test_noop_work :: proc(user_data: rawptr) {}

// pool_test_dispose runs when a job is dropped without `done` firing.
pool_test_dispose :: proc(user_data: rawptr) {
	job := cast(^Pool_Dispose_Job)user_data
	sync.atomic_add(job.disposed, 1)
}

@(test)
threadpool_shutdown_disposes_undelivered_jobs :: proc(t: ^testing.T) {
	// A queued backlog (more jobs than workers) torn down before the loop ever runs:
	// no completion is delivered, so every job's `dispose` must run exactly once (and
	// its `done` never does), letting a caller release user_data on abnormal teardown.
	// destroy joins the workers, so a join that never returns hangs here.
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	disposed := 0
	N :: 16
	jobs: [N]Pool_Dispose_Job
	for i in 0 ..< N {
		jobs[i] = Pool_Dispose_Job {
			disposed = &disposed,
		}
		testing.expect(t, pool_submit(&loop, pool_test_noop_work, nil, &jobs[i], pool_test_dispose))
	}
	destroy(&loop) // no loop run → no completion delivered → all N jobs disposed
	testing.expect_value(t, sync.atomic_load(&disposed), N)
}

@(test)
threadpool_ring_preserves_fifo_across_grow_and_wrap :: proc(t: ^testing.T) {
	// Exercise a client's job ring directly (no workers, fully deterministic): fill past
	// capacity (grow), partially drain so the head advances, refill so the live region
	// wraps past the end, then push past capacity again so growth happens WHILE the
	// region is wrapped (the unwrap-copy path). Every job must dequeue exactly once in
	// submit order. (job_ring_* are pointer-only; no Loop/threads needed.)
	ring := Job_Ring{}
	defer if ring.buf != nil {
		delete(ring.buf)
	}

	jobs: [20]Pool_Job
	expect := 0
	pushed := 0

	// Grow 0 -> 8 and fill.
	for ; pushed < 8; pushed += 1 {
		job_ring_push(&ring, &jobs[pushed], context.allocator)
	}
	// Drain 6: head advances to 6, two live entries remain.
	for _ in 0 ..< 6 {
		testing.expect(t, job_ring_pop(&ring) == &jobs[expect], "fifo before wrap")
		expect += 1
	}
	// Refill to capacity: the live region now wraps past the end of the 8-slot backing.
	for ; pushed < 14; pushed += 1 {
		job_ring_push(&ring, &jobs[pushed], context.allocator)
	}
	// Push past capacity: growth happens while the live region is wrapped (8 -> 16).
	for ; pushed < 20; pushed += 1 {
		job_ring_push(&ring, &jobs[pushed], context.allocator)
	}
	// Drain everything: exactly once, still in submit order.
	for ring.count > 0 {
		testing.expect(t, job_ring_pop(&ring) == &jobs[expect], "fifo after wrap+grow")
		expect += 1
	}
	testing.expect_value(t, expect, 20)
}

// --- Per-tick temp arena reset ---

record_and_alloc_temp :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, 1)
	// Per-tick scratch, like the runtime's fetch response parsing / fs paths.
	_, _ = mem.alloc(4096, allocator = context.temp_allocator)
}

@(test)
run_resets_temp_allocator_each_tick :: proc(t: ^testing.T) {
	// A fixed 8 KiB arena as the temp allocator: four ticks each allocating
	// 4 KiB of scratch only fit if run() resets the arena between ticks.
	buf: [8192]byte
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	context.temp_allocator = mem.arena_allocator(&arena)

	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	// Distinct deadlines so each callback fires on its own tick.
	for delay in 1 ..= 4 {
		set_timeout(&loop, record_and_alloc_temp, u64(delay), &rec)
	}

	run(&loop)

	expect_events(t, rec.events[:], []int{1, 1, 1, 1}) // no callback hit an exhausted arena
	testing.expect_value(t, arena.offset, 0) // every tick's scratch was reclaimed
}

@(test)
async_cancel_undoes_begin :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	// async_begin marks an off-loop op in flight; if dispatch then fails (e.g. a
	// worker thread couldn't spawn), async_cancel must undo it so the loop is not
	// kept alive — and run_until_idle must return immediately, not block.
	async_begin(&loop)
	testing.expect_value(t, pending_count(&loop), 1)
	async_cancel(&loop)
	testing.expect_value(t, pending_count(&loop), 0)
	testing.expect(t, !has_pending_work(&loop))
	testing.expect(t, !run_until_idle(&loop))
}

@(test)
backend_error_stops_run_drivers :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, HANG_BOUND)
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	// An in-flight off-loop op keeps the loop alive: has_pending_work stays true,
	// so without the backend_error escape the run drivers would spin forever once
	// platform_poll can no longer make progress (a fatal poll syscall error).
	async_begin(&loop)
	testing.expect(t, has_pending_work(&loop))

	// Simulate platform_poll flagging a fatal backend error.
	loop.backend_error = true

	// Both drivers must return promptly rather than park or spin: a regression here
	// never returns, and HANG_BOUND fails the test.
	testing.expect(t, !run_until_idle(&loop))
	run(&loop)
	testing.expect(t, loop.backend_error) // flag is preserved for the embedder
}

@(test)
cancelled_heap_timer_is_skipped_and_uncounted :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	set_timeout(&loop, record, 10, &rec) // -> 1
	mid := set_timeout(&loop, record_2, 20, &rec) // cancelled
	set_timeout(&loop, record_3, 30, &rec) // -> 3
	testing.expect_value(t, pending_count(&loop), 3)

	clear_timeout(&loop, mid)
	testing.expect_value(t, pending_count(&loop), 2) // O(1) counter dropped it

	run_until_idle(&loop)
	expect_events(t, rec.events[:], []int{1, 3})
	testing.expect_value(t, pending_count(&loop), 0)
}

record_now :: proc(loop: ^Loop, user_data: rawptr) {
	rec := cast(^Recorder)user_data
	append(&rec.events, int(now(loop)))
}

@(test)
many_timers_fire_in_sorted_order :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)

	rec := Recorder{}
	defer delete(rec.events)

	// Insert 64 timers with descending deadlines; the heap must emit ascending.
	N :: 64
	for i in 0 ..< N {
		set_timeout(&loop, record_now, u64((N - i) * 10), &rec)
	}
	testing.expect_value(t, pending_count(&loop), N)

	run_until_idle(&loop)
	testing.expect_value(t, len(rec.events), N)
	for i in 0 ..< N {
		testing.expect_value(t, rec.events[i], (i + 1) * 10)
	}
	testing.expect_value(t, pending_count(&loop), 0)
	testing.expect_value(t, loop.now_ms, u64(N * 10))
}

// IO_Probe records that a readiness watcher fired and stops watching so the loop
// can go idle (active_io_count → 0).
IO_Probe :: struct {
	loop:    ^Loop,
	watcher: ^IO_Watcher,
	fired:   bool,
}

io_probe_cb :: proc(loop: ^Loop, user_data: rawptr) {
	probe := cast(^IO_Probe)user_data
	probe.fired = true
	// Clear the callback before unwatching: the io_uring backend re-arms a watcher
	// from watcher.callback after the callback returns, and the byte is left unread
	// (so the fd stays readable), so without this the watcher would re-fire forever.
	// Mirrors how the fetch transport stops a settled watcher.
	probe.watcher.callback = nil
	unwatch_fd(loop, probe.watcher)
}

// watch_fd fires its callback when a watched socket becomes readable. This is the
// core readiness contract every backend must honour (epoll/kqueue/select); it is
// the regression guard against a backend that reports success from watch_fd but
// can never fire (the original Windows IOCP stub did exactly that, parking the
// loop forever).
@(test)
watch_fd_fires_on_readable_socket :: proc(t: ^testing.T) {
	// A watcher that never fires parks run_until_idle in a blocking poll for good.
	testing.set_fail_timeout(t, HANG_BOUND)
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	probe := IO_Probe {
		loop = &loop,
	}
	watcher := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = io_probe_cb,
		user_data = &probe,
	}
	probe.watcher = &watcher

	if !testing.expect(t, watch_fd(&loop, &watcher), "watch_fd should accept the socket") {
		return
	}

	testing.expect_value(t, loop.active_io_count, 1)

	// Make the server end readable, then drive the loop. The callback fires and
	// unwatches, dropping active_io_count to 0 so run_until_idle returns.
	_, serr := net.send_tcp(client, {42})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	run_until_idle(&loop)

	testing.expect(t, probe.fired, "watcher callback should have fired on readable socket")
	testing.expect_value(t, loop.active_io_count, 0)
}

// connect_loopback_pair builds a connected loopback TCP pair for the readiness
// tests: `client` is the write end, `server` the accepted end to watch. The
// listener is closed before returning (the established connection survives); the
// caller closes client and server. ok=false (sockets zeroed) on any setup failure.
connect_loopback_pair :: proc(t: ^testing.T) -> (client, server: net.TCP_Socket, ok: bool) {
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})

	if !testing.expect_value(t, lerr, nil) {
		return
	}

	defer net.close(listener)

	bound, berr := net.bound_endpoint(listener)

	if !testing.expect_value(t, berr, nil) {
		return
	}

	dialed, cerr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = bound.port})

	if !testing.expect_value(t, cerr, nil) {
		return
	}

	accepted, _, aerr := net.accept_tcp(listener)

	if !testing.expect_value(t, aerr, nil) {
		net.close(dialed)
		return
	}

	client = dialed
	server = accepted
	ok = true
	return
}

noop_io_cb :: proc(loop: ^Loop, user_data: rawptr) {}

// active_io_count must track the LOGICAL registered set, not the platform syscall
// result: a duplicate watch must not double-count (io_uring would otherwise arm a
// second poll), and a no-op unwatch — an fd already removed by the kernel on close,
// or io_uring's logical-only unwatch invoked twice — must not drive the count
// negative (a spurious decrement can let the loop exit with I/O still pending).
@(test)
io_count_accounting_is_idempotent :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	w := IO_Watcher {
		fd       = uintptr(server),
		mode     = .Read,
		callback = noop_io_cb,
	}

	testing.expect(t, watch_fd(&loop, &w), "first watch should register")
	testing.expect_value(t, loop.active_io_count, 1)

	testing.expect(t, !watch_fd(&loop, &w), "duplicate watch should be rejected")
	testing.expect_value(t, loop.active_io_count, 1)

	testing.expect(t, unwatch_fd(&loop, &w), "unwatch of a watched fd should succeed")
	testing.expect_value(t, loop.active_io_count, 0)

	testing.expect(t, !unwatch_fd(&loop, &w), "double unwatch should be a no-op")
	testing.expect_value(t, loop.active_io_count, 0)
}

// Immediate_Starvation drives the poll-starvation regression test: a setImmediate
// chain that keeps rescheduling itself until the watched socket fires.
Immediate_Starvation :: struct {
	loop:      ^Loop,
	watcher:   ^IO_Watcher,
	chain_len: int,
	io_fired:  bool,
}

starvation_immediate_cb :: proc(loop: ^Loop, user_data: rawptr) {
	st := cast(^Immediate_Starvation)user_data
	st.chain_len += 1

	// Keep an immediate perpetually pending until the I/O watcher fires. If a
	// did_work tick skips the poll phase entirely (the pre-fix behavior), the
	// watcher never fires and this chain never ends.
	if !st.io_fired {
		set_immediate(loop, starvation_immediate_cb, st)
	}
}

starvation_io_cb :: proc(loop: ^Loop, user_data: rawptr) {
	st := cast(^Immediate_Starvation)user_data
	st.io_fired = true
	st.watcher.callback = nil
	unwatch_fd(loop, st.watcher)
}

// A self-rescheduling setImmediate chain must not starve socket I/O: Node still
// runs the poll phase (timeout 0) every iteration while immediates are pending, so
// a ready fd is serviced rather than blocked until the chain ends. The regression
// (poll only runs when there is nothing else to do) leaves io_fired false forever.
@(test)
immediate_chain_does_not_starve_io :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	st := Immediate_Starvation {
		loop = &loop,
	}
	w := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = starvation_io_cb,
		user_data = &st,
	}
	st.watcher = &w

	if !testing.expect(t, watch_fd(&loop, &w)) {
		return
	}

	// Make the server end readable, then give the loopback byte time to land so the
	// very first non-blocking poll observes it.
	_, serr := net.send_tcp(client, {7})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	// Waits for the byte to reach `server`. A POLLIN poll(2) on it is the signal this
	// could wait on instead; left for the eventloop test split (#189 moves this file).
	time.sleep(20 * time.Millisecond)

	set_immediate(&loop, starvation_immediate_cb, &st)
	run_until_idle(&loop, 512)

	testing.expect(t, st.io_fired, "I/O watcher must fire despite a busy setImmediate chain")
	testing.expect_value(t, loop.active_io_count, 0)
	testing.expect_value(t, pending_count(&loop), 0)
}

// --- Stale-poll cancellation (#183) ---
//
// These exercise the watch/unwatch race that the io_uring backend must make
// memory-safe: a POLL_ADD that has (or may have) become ready before unwatch_fd
// is called must never dispatch its callback afterwards. They run on every backend
// — epoll removes the registration outright (EPOLL_CTL_DEL), io_uring cancels the
// poll and invalidates its generation token — and assert the same observable
// contract: no callback after unwatch. The assertions hold regardless of exact
// completion timing, so the tests are deterministic, not timing-dependent.

Watch_Counter :: struct {
	fired: int,
}

watch_count_cb :: proc(loop: ^Loop, user_data: rawptr) {
	c := cast(^Watch_Counter)user_data
	c.fired += 1
}

// Stop_Watch is a watcher that records its fire and immediately stops itself, so a
// loop driven to idle terminates even though the underlying fd stays readable.
Stop_Watch :: struct {
	loop:    ^Loop,
	watcher: ^IO_Watcher,
	fired:   int,
}

stop_watch_cb :: proc(loop: ^Loop, user_data: rawptr) {
	s := cast(^Stop_Watch)user_data
	s.fired += 1
	s.watcher.callback = nil
	unwatch_fd(loop, s.watcher)
}

// A completion that became ready before unwatch_fd was called must be dropped, not
// dispatched. The callback is intentionally left set across unwatch, so ONLY the
// backend cancellation (io_uring stale-token drop / epoll DEL) can suppress it —
// this is the regression guard for the use-after-free that motivated #183.
@(test)
unwatch_fd_drops_stale_io_completion :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	counter := Watch_Counter{}
	w := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = watch_count_cb,
		user_data = &counter,
	}

	if !testing.expect(t, watch_fd(&loop, &w)) {
		return
	}

	testing.expect_value(t, loop.active_io_count, 1)

	// Make the watched fd readable, but do NOT drive the loop: the completion is now
	// pending in the backend but unobserved.
	_, serr := net.send_tcp(client, {1})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	// Waits for the byte to reach `server`. A POLLIN poll(2) on it is the signal this
	// could wait on instead; left for the eventloop test split (#189 moves this file).
	time.sleep(20 * time.Millisecond)

	// Unwatch before the completion is drained, leaving the callback set.
	testing.expect(t, unwatch_fd(&loop, &w))
	testing.expect_value(t, loop.active_io_count, 0)

	// Reap whatever the backend produces (the cancelled poll and the cancel op on
	// io_uring); none of it may reach the callback.
	platform_poll(&loop, 20)
	platform_poll(&loop, 0)

	testing.expect_value(t, counter.fired, 0)
}

// After unwatch_fd, re-watching the SAME watcher struct (the backpressure
// pause→resume pattern) must dispatch the fresh registration while any straggling
// completion from the cancelled one is dropped. Verifies io_uring slot reuse and
// the generation bump distinguish the two.
@(test)
rewatch_after_unwatch_dispatches_live_watcher :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	stale := Watch_Counter{}
	w := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = watch_count_cb,
		user_data = &stale,
	}

	if !testing.expect(t, watch_fd(&loop, &w)) {
		return
	}

	_, serr := net.send_tcp(client, {1})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	// Waits for the byte to reach `server`. A POLLIN poll(2) on it is the signal this
	// could wait on instead; left for the eventloop test split (#189 moves this file).
	time.sleep(20 * time.Millisecond)

	// Pause: clear the callback (as the fetch transport does) and unwatch, then drain
	// the now-stale completion.
	w.callback = nil
	testing.expect(t, unwatch_fd(&loop, &w))
	platform_poll(&loop, 20)
	platform_poll(&loop, 0)

	// Resume: re-watch the same struct with a fresh, self-stopping callback. The fd
	// is still readable (the byte was never read), so the live poll fires once.
	live := Stop_Watch {
		loop    = &loop,
		watcher = &w,
	}
	w.callback = stop_watch_cb
	w.user_data = &live
	w.mode = .Read

	if !testing.expect(t, watch_fd(&loop, &w)) {
		return
	}

	run_until_idle(&loop, 64)

	testing.expect_value(t, stale.fired, 0) // the cancelled poll never dispatched
	testing.expect_value(t, live.fired, 1) // the fresh registration did
	testing.expect_value(t, loop.active_io_count, 0)
}

// Repeated arm→cancel cycles on a perpetually-readable fd: every armed poll has a
// completion racing its cancel, and every one must be dropped by its stale token.
// Models repeated backpressure pause/resume churn without ever dispatching stale.
@(test)
repeated_unwatch_never_dispatches_stale :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	counter := Watch_Counter{}
	w := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = watch_count_cb,
		user_data = &counter,
	}

	_, serr := net.send_tcp(client, {1})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	// Waits for the byte to reach `server`. A POLLIN poll(2) on it is the signal this
	// could wait on instead; left for the eventloop test split (#189 moves this file).
	time.sleep(20 * time.Millisecond)

	for _ in 0 ..< 8 {
		if !testing.expect(t, watch_fd(&loop, &w)) {
			return
		}

		testing.expect(t, unwatch_fd(&loop, &w))
		platform_poll(&loop, 5)
	}
	platform_poll(&loop, 5)
	platform_poll(&loop, 0)

	testing.expect_value(t, counter.fired, 0)
	testing.expect_value(t, loop.active_io_count, 0)
}

// Rearm_Self unwatches and immediately re-watches the SAME watcher struct from
// inside its own callback, until it has fired `limit` times. On io_uring this
// releases the slot (bumping its generation) and allocates a fresh one mid-dispatch,
// so the drain's post-callback re-validation must recognize the just-fired token as
// stale and NOT re-arm it, while the freshly-armed poll keeps the watcher live.
Rearm_Self :: struct {
	loop:    ^Loop,
	watcher: ^IO_Watcher,
	fired:   int,
	limit:   int,
}

rearm_self_cb :: proc(loop: ^Loop, user_data: rawptr) {
	s := cast(^Rearm_Self)user_data
	s.fired += 1
	unwatch_fd(loop, s.watcher)

	if s.fired >= s.limit {
		s.watcher.callback = nil // stop: no re-watch, loop drains to idle
		return
	}

	watch_fd(loop, s.watcher)
}

// A callback that unwatches then re-watches itself within a single dispatch must
// keep firing via its fresh registration, with no stale re-arm double-counting. This
// exercises the io_uring re-validation path that distinguishes a re-watch (new slot)
// from the just-completed poll (released slot) after the callback returns.
@(test)
rewatch_within_callback_keeps_watcher_live :: proc(t: ^testing.T) {
	client, server, ok := connect_loopback_pair(t)

	if !ok {
		return
	}

	defer net.close(client)
	defer net.close(server)

	loop: Loop
	init(&loop, real_time = true)
	defer destroy(&loop)

	// Make the fd permanently readable (the byte is never consumed), so each fresh
	// poll completes and the watcher keeps firing until it stops itself.
	_, serr := net.send_tcp(client, {1})

	if !testing.expect_value(t, serr, nil) {
		return
	}

	// Waits for the byte to reach `server`. A POLLIN poll(2) on it is the signal this
	// could wait on instead; left for the eventloop test split (#189 moves this file).
	time.sleep(20 * time.Millisecond)

	s := Rearm_Self {
		loop  = &loop,
		limit = 3,
	}
	w := IO_Watcher {
		fd        = uintptr(server),
		mode      = .Read,
		callback  = rearm_self_cb,
		user_data = &s,
	}
	s.watcher = &w

	if !testing.expect(t, watch_fd(&loop, &w)) {
		return
	}

	run_until_idle(&loop, 256)

	testing.expect_value(t, s.fired, 3) // fired exactly limit times across re-arms
	testing.expect_value(t, loop.active_io_count, 0) // final unwatch left nothing armed
}

// --- timer_index (O(1) clearTimeout) invariant + eager-removal regressions (PR #282) ---

// check_timer_index asserts the id->slot map matches the heap exactly and the heap order
// holds. A missed index update during a swap would surface here as a wrong slot.
check_timer_index :: proc(t: ^testing.T, loop: ^Loop) {
	testing.expect_value(t, len(loop.timer_index), len(loop.timers))
	for i in 0 ..< len(loop.timers) {
		idx, ok := loop.timer_index[loop.timers[i].id]
		testing.expect(t, ok, "live timer id missing from timer_index")
		testing.expect_value(t, idx, i)
	}
	for i in 1 ..< len(loop.timers) {
		parent := (i - 1) / 2
		// min-heap: parent must not be strictly greater than child.
		testing.expect(t, !timer_less(&loop.timers[i], &loop.timers[parent]), "heap order violated")
	}
}

@(private = "file")
test_lcg :: proc(s: ^u64) -> u64 {
	s^ = s^ * 6364136223846793005 + 1442695040888963407
	return s^ >> 33
}

// Sift-up moves earlier timers as smaller ones are inserted; cancelling a moved timer must
// find it at its current slot (not its insertion slot) and remove it without tombstones.
@(test)
timer_index_consistent_after_siftup_and_cancel :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)
	rec := Recorder{}
	defer delete(rec.events)

	ids: [8]Timer_ID
	// Descending delays: each insert is the new minimum, sifting to the root and pushing
	// the rest down — every insert moves existing entries.
	for k in 0 ..< 8 {
		ids[k] = set_timeout(&loop, record, u64((8 - k) * 1000), &rec, count_dispose)
	}
	check_timer_index(t, &loop)
	testing.expect_value(t, len(loop.timers), 8)

	testing.expect(t, clear_timeout(&loop, ids[0])) // inserted first, sifted deepest
	testing.expect(t, clear_timeout(&loop, ids[3]))
	testing.expect(t, clear_timeout(&loop, ids[5]))
	check_timer_index(t, &loop)
	testing.expect_value(t, len(loop.timers), 5) // eager removal: heap shrank, no tombstones
	testing.expect_value(t, rec.dispose_count, 3)
	testing.expect(t, !clear_timeout(&loop, ids[0])) // already removed → no-op
}

// A re-armed interval lives back in the heap each fire; an external clear must find the
// re-armed instance via the index and remove it cleanly.
@(test)
interval_rearm_then_external_cancel :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)
	rec := Recorder{}
	defer delete(rec.events)

	id := set_interval(&loop, record, 10, &rec, count_dispose)
	for _ in 0 ..< 3 {
		run_next(&loop)
	}
	testing.expect(t, len(rec.events) >= 1)
	testing.expect_value(t, len(loop.timers), 1)
	check_timer_index(t, &loop)

	testing.expect(t, clear_interval(&loop, id))
	testing.expect_value(t, len(loop.timers), 0)
	testing.expect_value(t, len(loop.timer_index), 0)
	testing.expect_value(t, rec.dispose_count, 1)
	testing.expect(t, !run_until_idle(&loop))
}

// Randomized arm/cancel churn: the id->slot invariant must hold after every operation.
@(test)
timer_index_invariant_under_random_churn :: proc(t: ^testing.T) {
	loop: Loop
	init(&loop)
	defer destroy(&loop)
	rec := Recorder{}
	defer delete(rec.events)

	live: [dynamic]Timer_ID
	defer delete(live)
	seed: u64 = 0x9E3779B97F4A7C15

	for _ in 0 ..< 1500 {
		r := test_lcg(&seed)

		if len(live) == 0 || (r & 1) == 0 {
			id := set_timeout(&loop, record, u64(r % 100000 + 1), &rec, count_dispose)
			append(&live, id)
		} else {
			pick := int((r >> 1) % u64(len(live)))
			testing.expect(t, clear_timeout(&loop, live[pick]))
			unordered_remove(&live, pick)
		}

		if len(loop.timers) != len(loop.timer_index) {
			testing.expect_value(t, len(loop.timer_index), len(loop.timers))
			return
		}
	}
	check_timer_index(t, &loop)
	testing.expect_value(t, len(loop.timers), len(live))
	for id in live {
		clear_timeout(&loop, id)
	}
	testing.expect_value(t, len(loop.timers), 0)
	testing.expect_value(t, len(loop.timer_index), 0)
}
