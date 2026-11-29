// Linux-only: pkg/http's transport is Linux's, and the fixture origin is
// page_network_script_test.odin's.
#+build linux
package lava_runtime

import "core:fmt"
import "core:strings"
import "core:testing"
import eventloop "lava:pkg/runtime/eventloop"

// An aborted fetch() ends its transfer (fetch.odin fetch_cancel_fn_cb): the connection
// goes away, rather than the request running on to its answer with nobody left to read
// it. Not oracle-able: the page sees the same AbortError either way, since fetch.js
// settles the abort itself; only the origin sees whether the request was cancelled.
// The origin's /hang never answers while the client is still there, so a transfer the
// abort did not cancel keeps the page's loop alive for HANG_WAIT and is answered.
@(test)
fetch_abort_cancels_the_transfer :: proc(t: ^testing.T) {
	o, ok := script_origin_start(t)

	if !ok {
		return
	}

	// The abort comes from a timer, so the request is in flight (connected or
	// connecting) by then. The last timer is the sentinel: a rejection handler that
	// never ran fails the page.
	src := strings.concatenate(
		{
			fmt.tprintf("const url = 'http://127.0.0.1:%d/hang';\n", o.port),
			`let seen = 'none';
const ac = new AbortController();
fetch(url, { signal: ac.signal }).then(
  () => { seen = 'resolved'; },
  (e) => { seen = e.name; },
);
setTimeout(() => {
  ac.abort();
  setTimeout(() => {
    if (seen !== 'AbortError') throw new Error('the fetch settled as ' + seen);
  }, 0);
}, 20);`,
		},
		context.temp_allocator,
	)
	loop := eventloop.init(real_time = true)
	// eval consumes (destroys) the loop on every path; do not destroy it here.
	result := eval(src, "<fetch-abort-cancels>", &loop, false)
	defer result_destroy(&result)

	testing.expectf(
		t,
		result.status == .Ok && result.exit_code == 0,
		"page: status=%v exit=%d message=%q",
		result.status,
		result.exit_code,
		result.message,
	)
	// After the join, not before: a request the abort ended without closing its socket
	// lets the page finish at once, while the origin is still waiting on the connection;
	// only once it has given up waiting does the count say so.
	answered := script_origin_stop(o)
	testing.expectf(
		t,
		answered == 0,
		"the origin answered %d aborted request(s): the abort left its connection open",
		answered,
	)
}
