package lava_runtime

import "base:runtime"
import "core:c"
import "core:os"
import "core:sync"
import jsc "lava:pkg/jsc"

// CONSOLE_PRELUDE evaluates to a factory function which, given the two native
// write primitives (stdout, stderr), builds the Node `console` object and
// installs it on globalThis. Implemented in JS (like Node) so util.format
// substitution, value inspection, grouping and table rendering stay simple. The
// primitives arrive as arguments, so they are never visible on globalThis.
@(private = "file")
CONSOLE_PRELUDE :: #load("js/bootstrap/console.js", string)

// The full `console` surface (util.format `%s/%d/%j` substitution, group
// indentation, `table`, `time`/`count`, `assert`/`trace`/`dir`, …) is
// implemented in JavaScript — see CONSOLE_PRELUDE / install_console — exactly
// as Node implements lib/internal/console. The native layer only exposes two
// raw write primitives so stdout and stderr stay under Odin's control.

// output_mutex serializes ALL process output (stdout AND stderr) so that under N workers (Slice 3a)
// concurrent writes can't interleave mid-line. process_write is the single locked writer every output
// path must use — console, uncaught/rejection reports, internal init failures — writing each message's
// parts under one lock so a whole line lands atomically relative to other workers.
@(private = "file")
output_mutex: sync.Mutex

// process_write_all writes every byte of `data` to `fd`, or reports why it could not.
//
// Params:
//   fd     Destination file; the caller must already hold output_mutex.
//   data   Bytes to write; an empty slice is a no-op success.
// Returns:
//   written  Bytes actually delivered — equal to len(data) on success.
//   err      The error that stopped the loop; nil when everything was written.
// Node:
//   node writes files and TTYs synchronously on POSIX and QUEUES pipes on its loop,
//   flushing before a natural exit. On a natural exit `console.log('x'.repeat(300000))`
//   delivers 300001 bytes where Lava delivered 65536 (node 26.13.0, parent-set O_NONBLOCK
//   pipe). It is not a blanket "node never truncates": across `process.exit(0)` node drops
//   its queued write and delivers 65536 on the same harness — the exact signature this
//   fix removes from Lava.
// Deviates:
//   Two, both from writing synchronously where node queues, and both measured on that
//   harness. (1) A full stdout parks the loop thread in poll(2) until the reader drains:
//   during a 2s stall node fired 19 timer ticks and Lava fired 0. Lava already behaved
//   this way for a BLOCKING pipe; the fix makes it reachable for a non-blocking one too.
//   (2) `console.log(big); process.exit(0)` delivers everything here and 65536 under node.
//   Blocking was chosen over dropping bytes. Pinned by tests/stdio/stdio-write.test.mjs.
//
// Two distinct failures are folded in here, and only the first is obvious. `os.write`
// loops on a SHORT write but abandons the loop on any errno (core/os/file_linux.odin),
// and the previous caller discarded both `n` and `err` — so a full pipe ended the write
// and reported success. Nothing in Lava sets O_NONBLOCK on fd 1/2, which is exactly why
// this was invisible: the flag is INHERITED from whatever launched the process, so an
// ordinary shell pipe never reproduces it and a process manager does.
//
// The EAGAIN retry deliberately blocks rather than spins. A busy loop on a full pipe
// burns a core until the reader drains; waiting for writability is what the kernel
// interface is for. EINTR carries no information about the fd and is simply retried.
@(private = "file")
process_write_all :: proc(fd: ^os.File, data: []byte) -> (written: int, err: os.Error) {
	rest := data
	for len(rest) > 0 {
		n, werr := os.write(fd, rest)

		if n > 0 {
			written += n
			rest = rest[n:]
		}

		// A successful write of zero bytes would loop forever holding output_mutex.
		// Unreachable on Linux/darwin (core:os forces an error), but Windows'
		// WriteFile on a PIPE_NOWAIT handle returns TRUE with 0 written and
		// GetLastError() 0, which core:os maps to a nil error. Bail rather than spin.
		if werr == nil {
			if n == 0 {
				return written, .Unexpected_EOF
			}

			continue
		}

		if !stdio_retryable(werr) {
			return written, werr
		}

		// A retryable error with no progress means the fd is full (or a signal landed).
		// Wait for it to become writable instead of spinning; on the platforms where
		// this cannot be expressed the wait is a no-op and the loop simply retries.
		if n == 0 {
			stdio_wait_writable(fd)
		}
	}
	return written, nil
}


// process_write serializes a whole message under output_mutex so a line lands atomically
// relative to other workers. It now writes every byte across a retryable stall instead of
// stopping at one buffer-full.
//
// A NON-retryable failure is still swallowed, and deliberately: there is no channel to
// report it on from a `proc "c"` callback, and node's own stdout error is equally
// invisible for console.log — `lava run big.js | head -c 100` and the node equivalent both
// exit 0 in ~0.04s. An earlier version of this comment claimed it "gives up loudly", which
// was never true; the returns are discarded.
process_write :: proc(fd: ^os.File, parts: ..string) {
	sync.lock(&output_mutex)
	defer sync.unlock(&output_mutex)
	for p in parts {
		if len(p) == 0 {
			continue
		}

		process_write_all(fd, transmute([]byte)p)
	}
}

@(private = "file")
console_raw_write :: proc(
	fd: ^os.File,
	ctx: jsc.JSContextRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
) {
	if argument_count < 1 {
		return
	}

	text, allocated := jsc_value_to_string_or_default(ctx, arguments[0])
	process_write(fd, text)

	if allocated {
		delete(text, context.allocator)
	}
}

@(private = "file")
console_stdout_write_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	console_raw_write(os.stdout, ctx, argument_count, arguments)
	return jsc.JSValueMakeUndefined(ctx)
}

@(private = "file")
console_stderr_write_cb :: proc "c" (
	ctx: jsc.JSContextRef,
	function: jsc.JSObjectRef,
	this_object: jsc.JSObjectRef,
	argument_count: c.size_t,
	arguments: [^]jsc.JSValueRef,
	exception: ^jsc.JSValueRef,
) -> jsc.JSValueRef {
	context = runtime.default_context()
	console_raw_write(os.stderr, ctx, argument_count, arguments)
	return jsc.JSValueMakeUndefined(ctx)
}

// install_console builds the full `console` object. CONSOLE_PRELUDE evaluates
// to a factory function `(out, err) => { … }`; we call it with the two native
// write primitives passed directly as arguments. The primitives are therefore
// never exposed on globalThis — no transient leak for user code to capture, and
// no `delete` that would push the global object into JSC's dictionary mode. The
// only property the prelude adds to globalThis is `console` itself.
install_console :: proc(ctx: jsc.JSContextRef, global: jsc.JSObjectRef) {
	out_fn := make_native_function(ctx, "__lava_write_out", console_stdout_write_cb)
	err_fn := make_native_function(ctx, "__lava_write_err", console_stderr_write_cb)

	if out_fn == nil || err_fn == nil {
		return
	}

	override_dir := js_override_dir()
	factory := eval_internal_source(ctx, "lava:console", override_dir, "js/bootstrap/console.js", CONSOLE_PRELUDE)

	if factory == nil || !jsc.JSValueIsObject(ctx, factory) {
		return
	}

	args := [2]jsc.JSValueRef{cast(jsc.JSValueRef)out_fn, cast(jsc.JSValueRef)err_fn}
	exception: jsc.JSValueRef
	jsc.JSObjectCallAsFunction(ctx, cast(jsc.JSObjectRef)factory, nil, 2, raw_data(args[:]), &exception)

	if exception != nil {
		report_internal_exception(ctx, "lava:console", exception)
	}
}
