// Linux-only: the private-ABI host-call path is Linux's, and RSS is read from /proc.
#+build linux
package jsc

import "core:log"
import "core:mem"
import "core:testing"
import testutil "lava:pkg/testutil"

// A name's characters are JSC's own allocation (bmalloc/libpas): neither an Odin tracking
// allocator nor glibc's mallinfo2 sees them, so RSS is the count left, with names large
// enough to show in it. Measured over the second NAME_CHURN_ROUNDS names (x86_64,
// javascriptcoregtk 2.52.6): -4 to 164 KB in 100 runs, 25 each on 1, 2, 4
// and 16 cores of a loaded machine; 68 MB with the names leaked, in each of 10 runs. The
// slack sits far from both.
@(private = "file")
NAME_CHURN_LENGTH :: 64 * 1024
@(private = "file")
NAME_CHURN_ROUNDS :: 1000
@(private = "file")
NAME_CHURN_SLACK :: 16 * 1024 * 1024

@(private = "file")
name_churn_host :: proc "c" (global: rawptr, frame: [^]u64) -> i64 {
	return transmute(i64)JSValueMakeUndefined(JSContextRef(global))
}

// A host function's name is freed with the function. One runner thread: RSS is
// process-wide.
@(test)
host_function_churn_frees_the_names :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("skipped: RSS is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}

	lava_jsc_init()
	gctx := JSGlobalContextCreate(nil)

	if !testing.expect(t, gctx != nil, "could not create a JSC global context") {
		return
	}

	defer JSGlobalContextRelease(gctx)
	ctx := cast(JSContextRef)gctx
	name := make([]byte, NAME_CHURN_LENGTH)
	defer delete(name)
	mem.set(raw_data(name), 'n', len(name))

	// Every name differs (its first bytes count up): JSC shares one executable, and with
	// it one name, between host functions of the same native and name.
	churn :: proc(t: ^testing.T, ctx: JSContextRef, name: []byte, rounds: int) -> bool {
		for i in 0 ..< rounds {
			for b in 0 ..< 4 {
				name[b] = 'a' + byte((i >> uint(4 * b)) & 15)
			}

			_, ok := host_function_create(ctx, string(name), name_churn_host, 0)

			if !testing.expect(t, ok, "host_function_create declined") {
				return false
			}

			if i % 50 == 49 {
				collect_garbage_now(ctx)
			}
		}
		return true
	}

	if !churn(t, ctx, name, NAME_CHURN_ROUNDS) {
		return
	}

	warm := int(testutil.process_rss_bytes())

	if !churn(t, ctx, name, NAME_CHURN_ROUNDS) {
		return
	}

	end := int(testutil.process_rss_bytes())
	log.infof("rss %d KB -> %d KB over %d names", warm / 1024, end / 1024, NAME_CHURN_ROUNDS)
	testing.expect(t, warm > 0, "RSS could not be read")
	testing.expectf(
		t,
		end - warm < NAME_CHURN_SLACK,
		"RSS grew by %d KB over %d host functions: their names were not freed",
		(end - warm) / 1024,
		NAME_CHURN_ROUNDS,
	)
}
