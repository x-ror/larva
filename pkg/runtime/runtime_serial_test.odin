// Linux-only: every test here takes a census of /proc/self/fd, swaps fd 2, tightens
// RLIMIT_NOFILE or reads a process-wide counter, and the descriptors they count are
// Linux's (the WebKitGTK RunLoop timer's, the page runner's loop).
#+build linux
package lava_runtime

// The serial lane (CLAUDE.md §6): tests that read or change process-wide state. Under
// the runner's default thread pool every other test's descriptors, VMs and fd 2 writes
// land in what these observe, so each one skips, and logs that it skips, unless the
// binary was built with -define:ODIN_TEST_THREADS=1. `make test-odin-serial` runs
// exactly the @(test) procs of the *_serial_test.odin files (plus two shared-thread
// canaries) that way, and fails if the runner reports a different number.

import "base:runtime"
import "core:log"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import eventloop "lava:pkg/eventloop"
import jsc "lava:pkg/jsc"
import testutil "lava:pkg/testutil"

// The census half of repeated_eval_reuses_pooled_vm (vm_pool_test.odin, which keeps the
// pool counters): 40 evals on the thread's pooled VM leave its timerfd count where the
// first eval left it. Process-wide census, so one runner thread only (fd_census).
@(test)
repeated_eval_reuses_pooled_vm_census :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("timerfd census skipped: needs -define:ODIN_TEST_THREADS=1 (make test-odin-serial)")
		return
	}
	run_one :: proc(t: ^testing.T) {
		loop := eventloop.init()
		result := eval("globalThis.x = [1, 2, 3].map(n => n * 2).join(',');", "<vm-pool-test>", &loop, false)
		defer result_destroy(&result)
		testing.expect_value(t, result.status, Status.Ok)
	}
	run_one(t)
	fds_before := testutil.fd_census(timerfds_only = true)
	for _ in 0 ..< 40 {
		run_one(t)
	}
	testing.expect_value(t, testutil.fd_census(timerfds_only = true), fds_before)
}

// A released VM's RunLoop timer source closes its timerfd only when the thread's context
// is next iterated (session probe p4), and vm_pool_destroy iterates once after its
// releases. Before the drive this descriptor outlived the VM for the life of the thread.
// Process-wide census, so only meaningful on one runner thread (fd_census).
@(test)
vm_pool_releases_its_timerfds :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: /proc/self/fd is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	on_fresh_thread(t, proc(t: ^testing.T) {
		pool: VM_Pool
		vm_pool_init(&pool, 4, context.allocator)
		before := testutil.fd_census(timerfds_only = true)
		vms: [4]^VM
		for &vm in vms {
			vm, _ = vm_acquire(&pool)
			ctx := vm_create_context(vm, nil)
			src := jsc.JSStringCreateWithUTF8CString("var q = []; for (let i = 0; i < 20000; i++) q.push({ i }); 0")
			jsc.JSEvaluateScript(cast(jsc.JSContextRef)ctx, src, nil, nil, 1, nil)
			jsc.JSStringRelease(src)
			jsc.JSGlobalContextRelease(ctx)
		}
		for vm in vms {
			vm_release(vm)
		}
		live := testutil.fd_census(timerfds_only = true)
		vm_pool_destroy(&pool)
		after := testutil.fd_census(timerfds_only = true)
		log.infof("timerfds: %d before, %d with 4 VMs, %d after their release", before, live, after)
		testing.expectf(
			t,
			live > before,
			"no timerfd while the VMs lived (%d -> %d): the census cannot see them",
			before,
			live,
		)
		testing.expectf(t, after == before, "%d timerfd(s) outlived their VMs", after - before)
	})
}

// A retired VM's RunLoop timerfd closes at its retirement, not at the pool's (or the
// thread's) end: vm_release iterates the RunLoop once after JSContextGroupRelease.
// Process-wide census, so only meaningful on one runner thread (fd_census); on a fresh
// thread, so the thread's RunLoop is driven (on_fresh_thread).
@(test)
vm_retirement_closes_the_retired_vms_timerfd :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: /proc/self/fd is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	on_fresh_thread(t, proc(t: ^testing.T) {
		pool: VM_Pool
		vm_pool_init(&pool, 1, context.allocator)
		defer vm_pool_destroy(&pool)
		pool.retire_after_pages = 1
		before := testutil.fd_census(timerfds_only = true)
		vm, err := vm_acquire(&pool)

		if err != .None {
			testing.fail_now(t, "vm_acquire failed")
		}

		ctx := vm_create_context(vm, nil)
		src := jsc.JSStringCreateWithUTF8CString("var q = []; for (let i = 0; i < 20000; i++) q.push({ i }); 0")
		jsc.JSEvaluateScript(cast(jsc.JSContextRef)ctx, src, nil, nil, 1, nil)
		jsc.JSStringRelease(src)
		jsc.JSGlobalContextRelease(ctx)
		live := testutil.fd_census(timerfds_only = true)
		vm_release(vm)
		after := testutil.fd_census(timerfds_only = true)
		_, _, retired := vm_pool_stats(&pool)
		testing.expect_value(t, retired, 1)
		testing.expect_value(t, len(pool.vms), 0)
		testing.expectf(
			t,
			live > before,
			"no timerfd while the VM lived (%d -> %d): the census cannot see it",
			before,
			live,
		)
		testing.expectf(t, after == before, "%d timerfd(s) outlived the retired VM", after - before)
	})
}

@(private = "file")
RETIRE_CHURN_PAGES :: 1000

@(private = "file")
RETIRE_CHURN_WARMUP :: 100

@(private = "file")
RETIRE_CHURN_SOURCE :: "globalThis.keep = Array.from({ length: 5000 }, (_, i) => ({ i })); setTimeout(() => {}, 0);"

@(private = "file")
Retire_Churn :: struct {
	// Pages are reopened from on_done until `opened` reaches `target`.
	target, opened, reported, ok: int,
	first_bad:                    Page_Outcome,
}

@(private = "file")
retire_churn_done :: proc(runner: ^Page_Runner, user_data: rawptr, result: Result) {
	c := cast(^Retire_Churn)user_data
	o: Page_Outcome
	record_page_outcome(runner, &o, result)
	c.reported += 1

	if o.status == .Ok && o.kill == .None && o.exit == 0 {
		c.ok += 1
	} else if !c.first_bad.done {
		c.first_bad = o
	}

	if c.opened < c.target {
		c.opened += 1
		page_runner_open(runner, RETIRE_CHURN_SOURCE, "<churn>", RETIRE_LIMITS, c)
	}
}

// retire_churn_to runs pages through both slots until `target` pages have been opened
// in all, and returns once none is live, so every census is taken in the same state.
@(private = "file")
retire_churn_to :: proc(runner: ^Page_Runner, c: ^Retire_Churn, target: int) {
	c.target = target
	for _ in 0 ..< 2 {
		c.opened += 1
		page_runner_open(runner, RETIRE_CHURN_SOURCE, "<churn>", RETIRE_LIMITS, c)
	}
	page_runner_run(runner)
}

// RETIRE_CHURN_RSS_SLACK bounds the RSS growth between the warm-up and the churn's end.
// Each retirement gives its VM's heap back; what is left is malloc's high-water mark
// moving. Measured on this case (two runs, one runner thread, Ryzen 7 7700X, 2026-11-26):
// +6.8 MB and +8.0 MB; with the retired VMs' groups never released, +720 MB and 90 more
// descriptors (one run). The bound sits far from both.
@(private = "file")
RETIRE_CHURN_RSS_SLACK :: 32 * 1024 * 1024

// 1000 pages through 2 slots with a page cap of 10 — a retirement every 10 pages per VM,
// ~100 VMs in all — leave the process's descriptor count where it was after the first
// 100 pages, and its RSS within RETIRE_CHURN_RSS_SLACK of it. One runner thread
// (fd_census), on a fresh thread so the RunLoop is driven. The runner's own
// between-rounds dispatch also closes a retired VM's timerfd here, so this case does
// not pin vm_retire's iteration — vm_retirement_closes_the_retired_vms_timerfd does; it
// pins that a retirement gives the VM back at all.
@(test)
runner_churn_with_retirement_keeps_fds_flat_and_rss_bounded :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: /proc/self/fd is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	on_fresh_thread(t, proc(t: ^testing.T) {
		runner: Page_Runner
		c: Retire_Churn

		if !page_runner_init(&runner, 2, retire_churn_done, context.allocator) {
			testing.expect(t, false, "page_runner_init failed")
			return
		}

		runner.pool.retire_after_pages = 10
		// The warm-up has retired VMs several times, so first-touch growth is behind it.
		retire_churn_to(&runner, &c, RETIRE_CHURN_WARMUP)
		fds_warm := testutil.fd_census()
		rss_warm := int(os_process_rss_bytes())
		retire_churn_to(&runner, &c, RETIRE_CHURN_PAGES)
		fds_end := testutil.fd_census()
		rss_end := int(os_process_rss_bytes())
		_, created, retired := vm_pool_stats(&runner.pool)
		kept := len(runner.pool.vms)
		page_runner_destroy(&runner)
		log.infof(
			"churn: %d VMs created, %d retired; fds %d -> %d; rss %d KB -> %d KB",
			created,
			retired,
			fds_warm,
			fds_end,
			rss_warm / 1024,
			rss_end / 1024,
		)
		testing.expect_value(t, c.reported, RETIRE_CHURN_PAGES)
		testing.expectf(
			t,
			c.ok == RETIRE_CHURN_PAGES,
			"%d of %d pages ended .Ok; first other: %s",
			c.ok,
			RETIRE_CHURN_PAGES,
			describe_outcome(c.first_bad),
		)
		testing.expectf(t, retired >= 98, "only %d VMs retired over %d pages at a cap of 10", retired, c.reported)
		testing.expect_value(t, created, retired + kept)
		testing.expectf(t, fds_end == fds_warm, "descriptors grew from %d to %d over the churn", fds_warm, fds_end)
		testing.expectf(
			t,
			rss_end - rss_warm < RETIRE_CHURN_RSS_SLACK,
			"RSS grew by %d KB over the churn",
			(rss_end - rss_warm) / 1024,
		)
	})
}

// The dispatcher's own descriptors — a wake pipe and an epoll set per worker — and
// every page's loop descriptors are closed once shutdown returns, and so are the VMs'
// timerfds and each worker's RunLoop drive (its GLib context's wakeup eventfd and the
// drive's epoll set: runloop_thread_teardown). A VM's timerfd closes once the thread's
// RunLoop is iterated after the VM is released (vm_pool_releases_its_timerfds), and a
// worker's RunLoop also ends with the thread, before join returns — measured here at 0
// left of the 6 VMs' timerfds. Only meaningful on one runner thread (fd_census).
@(test)
dispatcher_closes_its_descriptors :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: /proc/self/fd is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	// Round 0 is a warm-up: JSC's one-time process initialisation opens descriptors of
	// its own on first use, which no dispatcher could close.
	before, timers_before, timers_live: int
	for round in 0 ..< 2 {
		before = testutil.fd_census()
		timers_before = testutil.fd_census(timerfds_only = true)
		tally: Dispatch_Tally
		dispatch_tally_init(&tally)
		d: Page_Dispatcher
		dispatch_init_or_fail(t, &d, 3, 2)
		recs: [30]Dispatch_Rec
		for &r in recs {
			r.tally = &tally
			page_dispatcher_submit(&d, "setTimeout(() => { throw 7; }, 5);", "<fd>", DISPATCH_LIMITS, &r)
		}
		testing.expect(t, dispatch_wait_done(&tally, len(recs), 30), "pages never finished")
		timers_live = testutil.fd_census(timerfds_only = true) - timers_before
		page_dispatcher_shutdown(&d)
		for r, i in recs {
			testing.expectf(t, r.reports == 1 && r.status == .Ok, "round %d page %d: %v", round, i, r)
		}
	}
	after := testutil.fd_census()
	timers := testutil.fd_census(timerfds_only = true) - timers_before
	log.infof("fd delta %d, timerfd delta %d (%d while the workers lived)", after - before, timers, timers_live)
	testing.expectf(t, timers_live > 0, "no VM timerfd while the workers lived: the census cannot see them")
	testing.expectf(t, timers == 0, "%d VM timerfds outlived the worker threads", timers)
	testing.expectf(t, after == before, "dispatcher left %d descriptors open", after - before)
}

// A dispatcher worker gives back its thread's host-native tables when it ends
// (host_native_thread_teardown); before, every thread that ran a page leaked them.
// Process-wide counter, so only meaningful on one runner thread.
@(test)
dispatcher_workers_give_back_their_host_tables :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: host_native_tables_live is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	before := host_native_tables_live()
	tally: Dispatch_Tally
	dispatch_tally_init(&tally)
	d: Page_Dispatcher
	dispatch_init_or_fail(t, &d, 3, 1)
	recs: [6]Dispatch_Rec
	for &r in recs {
		r.tally = &tally
		page_dispatcher_submit(&d, "atob('YQ=='); setTimeout(() => { throw 7; });", "<tables>", DISPATCH_LIMITS, &r)
	}
	testing.expect(t, dispatch_wait_done(&tally, len(recs), 30), "pages never finished")
	during := host_native_tables_live()
	page_dispatcher_shutdown(&d)
	after := host_native_tables_live()
	testing.expectf(
		t,
		during > before,
		"pages bound no host tables (%d -> %d): the test proves nothing",
		before,
		during,
	)
	testing.expectf(t, after == before, "worker threads left %d host-native table set(s) behind", after - before)
}

// A worker that cannot start (its wake pipe or epoll set refused: RLIMIT_NOFILE is
// pinned just above what is open) fails init as a whole, and the workers that did
// start are stopped and joined: nothing allocated stays out, no descriptor stays open.
// Mutates a process-wide limit, so one runner thread only.
@(test)
dispatcher_init_failure_leaves_nothing_behind :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: mutates RLIMIT_NOFILE process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	probe, probe_err := linux.epoll_create1({.FDCLOEXEC})

	if probe_err != nil {
		testing.fail_now(t, "could not open a probe descriptor")
	}

	linux.close(probe)
	before := testutil.fd_census()
	saved: linux.RLimit

	if linux.getrlimit(.NOFILE, &saved) != nil {
		testing.fail_now(t, "getrlimit failed")
	}

	// Room for a handful of descriptors above the lowest free number (3 per worker),
	// far short of the 64 workers asked for, whatever holes lie below.
	tight := linux.RLimit {
		cur = uint(probe) + 8,
		max = saved.max,
	}

	if linux.setrlimit(.NOFILE, &tight) != nil {
		testing.fail_now(t, "setrlimit failed")
	}

	d: Page_Dispatcher
	ok := page_dispatcher_init(&d, 64, 1, dispatch_record, allocator = alloc)
	linux.setrlimit(.NOFILE, &saved)
	testing.expect(t, !ok, "init succeeded with descriptors for only a few workers")

	if ok {
		page_dispatcher_shutdown(&d)
	}

	testing.expect(t, !page_dispatcher_submit(&d, "1", "<x>", DISPATCH_LIMITS), "a failed dispatcher accepted a page")
	testing.expect(
		t,
		track.total_allocation_count > 0,
		"init failed before it allocated anything: the cleanup path did not run",
	)
	sync.lock(&track.mutex)
	outstanding := len(track.allocation_map)
	sync.unlock(&track.mutex)
	testing.expectf(t, outstanding == 0, "failed init left %d allocations behind", outstanding)
	testing.expectf(t, testutil.fd_census() == before, "failed init left %d descriptors open", testutil.fd_census() - before)
}

// A budget spent inside the runtime install (page_create charges it to the page) is the
// page's kill, reported once, by its Result. The install's own steps see the watchdog's
// termination as an exception, and used to report each one as a runtime defect on the
// process's stderr — "lava: failed to initialize internal:loader: TypeError: undefined
// is not an object (evaluating 'req('internal/crypto/random').randomUUID')" from a page
// killed on a cold VM in runner_churn_of_mixed_fates_frees_everything_it_allocates, which
// the mutation gate then read as that test's failure. The TypeError itself came from the
// loader carrying on past the cut: builtin_compile_cb answered a terminated module "not a
// builtin", so `req` returned undefined to the loader's next line.
//
// On a fresh thread, so the VM is cold: the install then costs ~31 ms of thread CPU
// (-o:none test build, first page on a fresh thread, two runs; ~8-10 ms warm) against a
// spent budget's 1 ms watchdog floor. `state.roots[.Loader] == nil` proves the cut landed inside
// the install, so a machine fast enough to finish it under the floor fails the case
// instead of passing it on an uncut install.
@(test)
cpu_budget_spent_in_the_install_is_reported_by_the_result_alone :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipping stderr dup2 capture under multithreaded runner (make test-odin-serial)")
		return
	}

	on_fresh_thread(t, proc(t: ^testing.T) {
		capture, mem_err := linux.memfd_create("install-kill-stderr", {})

		if mem_err != .NONE {
			testing.fail_now(t, "setup: memfd_create failed")
		}

		defer linux.close(capture)
		saved, dup_err := linux.dup(2)

		if dup_err != .NONE {
			testing.fail_now(t, "setup: dup(2) failed")
		}

		defer linux.close(saved)
		// Other runner threads' output lands here too while it is swapped in; only the
		// install's own line is looked for.
		linux.dup2(capture, 2)

		page: Page
		loop := eventloop.init(real_time = true)
		live := page_create(&page, "<install-kill>", &loop, limits = {cpu_budget = 1e-6})
		loader_reached := page.state != nil && page.state.roots[.Loader] != nil
		result, _ := page_close(&page)
		defer result_destroy(&result)

		linux.dup2(saved, 2)
		size, _ := linux.lseek(capture, 0, .END)
		buf := make([]u8, max(size, 0), context.temp_allocator)
		n, _ := linux.pread(capture, buf, 0)
		written := string(buf[:max(n, 0)])

		testing.expect(t, !live, "page_create kept a page whose budget the install spent")
		testing.expect_value(t, result.kill, Kill_Reason.Cpu_Budget)
		testing.expect(t, !loader_reached, "setup: the install finished under the watchdog floor; nothing was cut")
		testing.expectf(
			t,
			!strings.contains(written, "failed to initialize"),
			"the kill was reported as an install failure: %q",
			written,
		)
	})
}
