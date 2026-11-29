package main

import "core:testing"
import lava "lava:pkg/runtime"
import eventloop "lava:pkg/runtime/eventloop"

// The page's error reporting (pkg/runtime/js/internal/error_event.js, report_uncaught and
// unhandled_rejection_cb in pkg/runtime/globals.odin): an uncaught error is the window's
// `error`, a rejection nobody handled its `unhandledrejection`, and one a handler
// canceled is not the page's failure (exit code 0). Lava-only for two reasons. Chrome
// fires `unhandledrejection` in a task after the rejecting one, so no recorded page case
// can observe it before `load` (tests/dom/cases/dom-error-events.page says so); and the
// exit code is Lava's own signal, which no oracle reads. The pages alternate canceling
// and not on one pooled VM, so a reporter one page's context left behind would show as a
// wrong exit code on the next. What the pages throw is not an Error, so no "Uncaught"
// line on stderr carries "Error:", the text the mutation gate reads the [ERROR] line by.

// The rejection is canceled; the handler checks what it was given and throws (an
// uncanceled error, exit 1) if anything is off — a handler that never ran leaves the
// rejection to fail the page instead.
REJECTION_CANCELED_SOURCE :: `
onunhandledrejection = function (e) {
  var got = e.type + ' ' + (e instanceof PromiseRejectionEvent) + ' ' + e.isTrusted + ' ' + e.cancelable + ' ' +
    e.reason + ' ' + (e.promise instanceof Promise) + ' ' + (this === globalThis);
  if (got !== 'unhandledrejection true true true r true true') throw new Error('unhandledrejection saw ' + got);
  e.preventDefault();
};
Promise.reject('r');
`

// The same rejection, seen and not canceled: the page's failure. Checking reason
// and calling preventDefault on mismatch turns an unreached/corrupt event into exit 0.
REJECTION_UNCANCELED_SOURCE :: `
addEventListener('unhandledrejection', function (e) { if (e.reason !== 'r') e.preventDefault(); });
Promise.reject('r');
`

// A timer's throw, canceled by window.onerror's `true` (its special five-argument form).
ERROR_CANCELED_SOURCE :: `
onerror = function (message, source, lineno, colno, error) {
  return arguments.length === 5 && message === 'Uncaught t' && error === 't';
};
setTimeout(function () { throw 't'; });
`

// The same throw with a handler that does not cancel; cancels if `error` drifted.
ERROR_UNCANCELED_SOURCE :: `
onerror = function (message, source, lineno, colno, error) { return error !== 't'; };
setTimeout(function () { throw 't'; });
`

@(test)
error_events_decide_the_exit_code :: proc(t: ^testing.T) {
	run :: proc(t: ^testing.T, source: string, want: int, what: string) {
		loop := eventloop.init()
		// eval consumes (destroys) the loop on every path.
		result := lava.eval(source, "<error-events-test>", &loop, false)
		defer lava.result_destroy(&result)
		testing.expectf(
			t,
			result.exit_code == want,
			"%s: exit code %d, want %d (%q)",
			what,
			result.exit_code,
			want,
			result.message,
		)
	}

	run(t, REJECTION_CANCELED_SOURCE, 0, "first canceled rejection")
	_, created_before, _ := lava.vm_pool_stats(lava.thread_vm_pool())
	for _ in 0 ..< 2 {
		run(t, REJECTION_UNCANCELED_SOURCE, 1, "uncanceled rejection")
		run(t, REJECTION_CANCELED_SOURCE, 0, "canceled rejection")
		run(t, ERROR_UNCANCELED_SOURCE, 1, "uncanceled error")
		run(t, ERROR_CANCELED_SOURCE, 0, "canceled error")
	}
	// The VM was reused: the pages above are contexts of one VM.
	_, created_after, _ := lava.vm_pool_stats(lava.thread_vm_pool())
	testing.expect_value(t, created_after, created_before)
}
