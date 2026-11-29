#+build linux
package larva_html

import "core:c"
import "core:log"
import "core:strings"
import "core:testing"
import testutil "lava:pkg/testutil"

// A document's memory is lexbor's, and lexbor allocates through libc malloc
// (lexbor_malloc; the shim installs no allocator), outside every Odin allocator: a
// tracking allocator sees none of it, so a document destroy that frees nothing would
// pass every allocator-checked test in this package. glibc's own count is the only
// place it shows, and that count is process-wide, hence one runner thread.

// What glibc's mallinfo2 reports (<malloc.h>, glibc 2.33+): ten size_t counters.
@(private = "file")
Mallinfo2 :: struct {
	arena, ordblks, smblks, hblks, hblkhd, usmblks, fsmblks, uordblks, fordblks, keepcost: c.size_t,
}

foreign import libc "system:c"

@(private = "file")
@(default_calling_convention = "c")
foreign libc {
	mallinfo2 :: proc() -> Mallinfo2 ---
}

// Bytes malloc has handed out and not had back: the small-block arenas' in-use bytes
// plus the mmap'd large blocks, over every arena.
@(private = "file")
malloc_in_use :: proc() -> int {
	m := mallinfo2()
	return int(m.uordblks + m.hblkhd)
}

// PARSE_CHURN_SLACK bounds the in-use growth over PARSE_CHURN_ROUNDS documents after a
// warm-up of 20, in bytes. Measured on glibc x86_64, under taskset -c 0-3, 50 rounds of a
// PARSE_CHURN_ELEMENTS-row document: the intact destroy grew in-use by 0 bytes in each of
// 30 runs; one that leaks the shim's hook (larva_html_hook_free removed) by 7200 bytes in
// each of 10 (144 a document); one that leaks the document (lxb_html_document_destroy
// removed) by ~82 MB. 2 KiB sits above the first with room for an allocator's noise and
// well below the smallest leak. 50 rounds keep the document mutant's run small.
@(private = "file")
PARSE_CHURN_SLACK :: 2 * 1024
@(private = "file")
PARSE_CHURN_ROUNDS :: 50
@(private = "file")
PARSE_CHURN_ELEMENTS :: 500

// Parsing and destroying documents in a loop gives lexbor's memory back: after a warm-up,
// malloc's in-use count stays flat over PARSE_CHURN_ROUNDS more.
@(test)
parse_destroy_churn_keeps_malloc_flat :: proc(t: ^testing.T) {
	when testutil.RUNNER_THREADS != 1 {
		log.info("malloc census skipped: mallinfo2 is process-wide; needs -define:ODIN_TEST_THREADS=1")
		return
	}

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "<!doctype html><title>churn</title><body><table>")
	for i in 0 ..< PARSE_CHURN_ELEMENTS {
		strings.write_string(&sb, `<tr class="row"><td id="c">cell <b>text</b> &amp; more</td></tr>`)
	}
	strings.write_string(&sb, "</table></body>")
	markup := transmute([]byte)strings.to_string(sb)

	churn :: proc(t: ^testing.T, markup: []byte, rounds: int) -> bool {
		for _ in 0 ..< rounds {
			p: Parser

			if !init(&p) {
				testing.expectf(t, false, "init: %s", error_message(&p))
				destroy(&p)
				return false
			}

			done := parse_all(&p, markup)
			destroy(&p)

			if !testing.expect(t, done, "parse_all failed") {
				return false
			}
		}
		return true
	}

	if !churn(t, markup, 20) {
		return
	}

	before := malloc_in_use()

	if !churn(t, markup, PARSE_CHURN_ROUNDS) {
		return
	}

	after := malloc_in_use()
	testing.expectf(
		t,
		after - before < PARSE_CHURN_SLACK,
		"malloc in-use grew by %d bytes over %d parse/destroy rounds (slack %d bytes)",
		after - before,
		PARSE_CHURN_ROUNDS,
		PARSE_CHURN_SLACK,
	)
}
