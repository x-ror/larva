#+build linux, darwin
package lava_runtime

import "core:strconv"
import "core:strings"
import "core:testing"

// What the first page's script spends before it ends, so that the second page, in the same
// VM, would see it on a clock the two shared.
@(private = "file")
EARLIER_PAGE_MS :: 200

// How far timeOrigin + now() may read from Date.now(): what the scheduler may put between
// two samples of one script, or of the native origin.
@(private = "file")
SAMPLE_SLACK_MS :: 100

@(private = "file")
clock_report :: proc(t: ^testing.T, script: string) -> (origin, skew: f64) {
	result := eval(script, "<time-origin>", echo_result = true)
	defer result_destroy(&result)

	if !testing.expectf(t, result.status == .Ok, "eval: %v %q", result.status, result.message) {
		return
	}

	parts := strings.split(result.message, " ", context.temp_allocator)

	if testing.expectf(t, len(parts) == 2, "report: %q", result.message) {
		origin, _ = strconv.parse_f64(parts[0])
		skew, _ = strconv.parse_f64(parts[1])
	}

	return
}

// A page's clock starts with the page (High Resolution Time: the time origin is the
// document's), so it says nothing of the pages before it on the thread, nor of how long
// the process has run. One page cannot show it: it would be the first.
@(test)
performance_time_origin_is_the_pages :: proc(t: ^testing.T) {
	REPORT :: "`${performance.timeOrigin} ${Date.now() - performance.timeOrigin - performance.now()}`"
	first, first_skew := clock_report(t, "const r = " + REPORT + "; while (performance.now() < 200) {} r")
	second, second_skew := clock_report(t, REPORT)

	testing.expectf(
		t,
		second - first >= EARLIER_PAGE_MS,
		"the second page's timeOrigin is %v ms after the first's, which ran for %v ms",
		second - first,
		EARLIER_PAGE_MS,
	)
	for skew in ([]f64{first_skew, second_skew}) {
		testing.expectf(t, abs(skew) < SAMPLE_SLACK_MS, "timeOrigin + now() is %v ms from Date.now()", skew)
	}
}
