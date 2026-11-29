#+build linux
package larva_html

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The html5lib part of the DOM oracle (tests/dom, CLAUDE.md §6 "Chrome oracle,
// document"), judged in-process: every record of tests/dom/html5lib/chrome.jsonl holds
// the input Chrome 158 was fed, its fragment context and the two views Chrome printed;
// the input is parsed here through the entry points `lava html` uses, in that context,
// and both views are compared byte for byte. The CLI path itself stays covered by the
// hand cases that scripts/run-dom-oracle.mjs runs through bin/lava.
//
// Nothing here reads a .dat file or derives a case: the record says what was parsed, so
// Lava and Chrome are judged on the same bytes by construction. What ties the records to
// the vendored html5lib-tests inputs is scripts/gen-html5lib-cases.mjs --check (and its
// node test, in make check-js): every case scripts/lib/html5lib-corpus.mjs derives has a
// record with its name, input and context, and no record has no case. The record floor
// in runtime/gates/case-counts.json keeps the file from shrinking, and the count check
// below fails a record that was read but not judged.
//
// The known-gap rules are the DOM runner's (judge in scripts/lib/web-oracle.mjs), per
// view: a gap listed in tests/dom/known-gaps.txt must print exactly its pin in
// tests/dom/html5lib/lava-pins.jsonl, a gap whose output changed fails, and a gap that
// now matches Chrome fails until its entry and pin are removed. Every mismatch is one
// `FAIL <case>.<view>` error, in case-name order. Whether a gap line names a real case
// and view is the DOM runner's check (scripts/run-dom-oracle.mjs), which reads every line
// of known-gaps.txt.

@(private = "file")
CORPUS_DIR :: #directory + "/../../tests/dom/html5lib"
@(private = "file")
KNOWN_GAPS :: #directory + "/../../tests/dom/known-gaps.txt"
// What every corpus case name starts with (GENERATED_PREFIX in scripts/lib/dom-oracle.mjs);
// known-gaps.txt entries without it are the hand cases', the DOM runner's business.
@(private = "file")
CASE_PREFIX :: "html5lib-"

@(private = "file")
Corpus_Header :: struct {
	chrome: string,
	date:   string,
	runs:   int,
}

// One record: what Chrome was fed — the input, and for a fragment the context element in
// html5lib's notation (`td`, `svg desc`; "" for a whole document) — and what it printed.
@(private = "file")
Corpus_Recording :: struct {
	name:      string,
	ctx:       string `json:"context"`, // `context` is an Odin keyword
	input:     string,
	tree:      string,
	serialize: string,
}

// A known gap's pinned Lava run, as `lava html` would end it: exit status and stdout.
@(private = "file")
Corpus_Pin :: struct {
	name:   string,
	view:   string,
	exit:   int,
	stdout: string,
}

@(private = "file")
Corpus_Tally :: struct {
	pass, known, fail: int,
}

@(test)
html5lib_corpus_matches_chrome :: proc(t: ^testing.T) {
	// Everything read from disk lives in one arena, so the runner's tracking allocator
	// sees only what pkg/html allocates while parsing, dumping and serializing.
	arena: virtual.Arena

	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil, "FAIL no arena for the corpus") {
		return
	}

	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	records, read := corpus_recordings(t, a)
	pins := corpus_pins(t, a)
	known := corpus_known_gaps(t, a)

	for unit in pins {
		if !known[unit] {
			testing.expectf(t, false, "FAIL %s: lava-pins.jsonl pins a view known-gaps.txt does not list", unit)
		}
	}

	tally: Corpus_Tally
	judged := 0

	for rec in records {
		tree, tree_exit := run_view(rec, true)
		markup, markup_exit := run_view(rec, false)
		judge_view(t, &tally, rec.name, "tree", rec.tree, tree, tree_exit, known, pins)
		judge_view(t, &tally, rec.name, "serialize", rec.serialize, markup, markup_exit, known, pins)

		delete(tree)
		delete(markup)
		free_all(context.temp_allocator)
		judged += 1
	}

	log.infof(
		"html5lib corpus: %d pass, %d known, %d fail; %d records judged of %d in chrome.jsonl",
		tally.pass,
		tally.known,
		tally.fail,
		judged,
		read,
	)
	// Nothing silently skipped: every record line of the file was read as a recording and
	// judged on both views. That the file holds every case is --check's and the floor's.
	views := tally.pass + tally.known + tally.fail
	testing.expectf(
		t,
		read > 0 && len(records) == read && judged == read && views == 2 * judged,
		"corpus counts disagree: %d record lines, %d recordings, %d judged, %d views",
		read,
		len(records),
		judged,
		views,
	)
}

// The verdict for one view, by judge's rules in scripts/lib/web-oracle.mjs: a pass is
// Chrome's bytes AND exit 0.
@(private = "file")
judge_view :: proc(
	t: ^testing.T,
	tally: ^Corpus_Tally,
	name, view, want, got: string,
	exit: int,
	known: map[string]bool,
	pins: map[string]Corpus_Pin,
) {
	unit := strings.concatenate({name, ".", view}, context.temp_allocator)
	listed := known[unit]

	if got == want && exit == 0 {
		if listed {
			testing.expectf(
				t,
				false,
				"FAIL %s: matches Chrome but is listed in known-gaps.txt; remove the entry and its pin",
				unit,
			)
			tally.fail += 1
		} else {
			tally.pass += 1
		}

		return
	}

	if !listed {
		testing.expectf(t, false, "FAIL %s: differs from Chrome (exit %d)\n%s", unit, exit, first_difference(want, got))
		tally.fail += 1
		return
	}

	pin, pinned := pins[unit]

	if !pinned {
		testing.expectf(t, false, "FAIL %s: known gap has no line in lava-pins.jsonl", unit)
		tally.fail += 1
		return
	}

	if got != pin.stdout || exit != pin.exit {
		testing.expectf(
			t,
			false,
			"FAIL %s: known gap drifted from its pinned Lava output (exit %d, pinned %d)\n%s",
			unit,
			exit,
			pin.exit,
			first_difference(pin.stdout, got),
		)
		tally.fail += 1
		return
	}

	tally.known += 1
}

// One view of one case as `lava html [--tree] [--fragment CTX] <file>` prints it
// (html_command in cmd/lava/main.odin): the same entry points in the same order, the
// markup with its one trailing newline, and a failure as exit 1 with nothing on stdout.
// The result is the caller's to delete.
@(private = "file")
run_view :: proc(rec: Corpus_Recording, tree: bool) -> (stdout: string, exit: int) {
	p: Parser
	defer destroy(&p)
	data := transmute([]byte)rec.input
	root: Node
	ok: bool

	if rec.ctx != "" {
		root, ok = parse_fragment(&p, rec.ctx, data)
	} else {
		ok = init(&p) && parse_all(&p, data)
		root = document(&p)
	}

	out: string

	if ok {
		switch {
		case tree:
			out, ok = dump_tree(root)
		case rec.ctx != "":
			out, ok = inner_html(root)
		case:
			out, ok = serialize(&p)
		}
	}

	if !ok {
		return "", 1
	}

	if tree {
		return out, 0
	}

	line := strings.concatenate({out, "\n"})
	delete(out)
	return line, 0
}

// chrome.jsonl: a header line naming the Chrome build, then one record per case, in
// name order as the file keeps them, and how many record lines the file has.
@(private = "file")
corpus_recordings :: proc(t: ^testing.T, a: runtime.Allocator) -> (records: [dynamic]Corpus_Recording, read: int) {
	records = make([dynamic]Corpus_Recording, a)
	seen := make(map[string]bool, a)
	lines, ok := jsonl_lines(t, "chrome.jsonl", a)

	if !ok || len(lines) == 0 {
		testing.expect(t, false, "FAIL chrome.jsonl has no header line")
		return
	}

	read = len(lines) - 1

	header: Corpus_Header

	if err := json.unmarshal_string(lines[0], &header, .JSON, a); err != nil || header.chrome == "" {
		testing.expectf(t, false, "FAIL chrome.jsonl:1 is not a header naming the Chrome build: %v", err)
	}

	for line, i in lines[1:] {
		rec: Corpus_Recording

		if err := json.unmarshal_string(line, &rec, .JSON, a); err != nil || rec.name == "" {
			testing.expectf(t, false, "FAIL chrome.jsonl:%d is not a recording: %v", i + 2, err)
			continue
		}

		if seen[rec.name] {
			testing.expectf(t, false, "FAIL %s: recorded twice in chrome.jsonl", rec.name)
			continue
		}

		seen[rec.name] = true
		append(&records, rec)
	}

	slice.sort_by(records[:], proc(x, y: Corpus_Recording) -> bool {
		return x.name < y.name
	})
	return
}

// lava-pins.jsonl: one line per pinned view, keyed `<case>.<view>` like known-gaps.txt.
@(private = "file")
corpus_pins :: proc(t: ^testing.T, a: runtime.Allocator) -> map[string]Corpus_Pin {
	pins := make(map[string]Corpus_Pin, a)
	lines, _ := jsonl_lines(t, "lava-pins.jsonl", a)

	for line, i in lines {
		pin: Corpus_Pin

		if err := json.unmarshal_string(line, &pin, .JSON, a); err != nil ||
		   pin.name == "" ||
		   (pin.view != "tree" && pin.view != "serialize") {
			testing.expectf(t, false, "FAIL lava-pins.jsonl:%d is not a pin: %v", i + 1, err)
			continue
		}

		unit := strings.concatenate({pin.name, ".", pin.view}, a)

		if unit in pins {
			testing.expectf(t, false, "FAIL %s: pinned twice in lava-pins.jsonl", unit)
			continue
		}

		pins[unit] = pin
	}

	return pins
}

// The corpus's entries in known-gaps.txt, `<case>.<view>`. The file's format (a stage
// and a reason per entry) is validated by the DOM runner, which reads the whole file.
@(private = "file")
corpus_known_gaps :: proc(t: ^testing.T, a: runtime.Allocator) -> map[string]bool {
	known := make(map[string]bool, a)
	bytes, err := os.read_entire_file(KNOWN_GAPS, a)

	if err != nil {
		testing.expectf(t, false, "FAIL cannot read %s: %v", KNOWN_GAPS, err)
		return known
	}

	for raw in strings.split_lines(string(bytes), a) {
		line := strings.trim_space(raw)

		if line == "" || strings.has_prefix(line, "#") {
			continue
		}

		end := strings.index_any(line, " \t")
		unit := line if end < 0 else line[:end]

		if strings.has_prefix(unit, CASE_PREFIX) {
			known[unit] = true
		}
	}

	return known
}

// The lines of a JSONL file under CORPUS_DIR; its final newline ends the last record.
@(private = "file")
jsonl_lines :: proc(t: ^testing.T, file: string, a: runtime.Allocator) -> (lines: []string, ok: bool) {
	bytes, err := os.read_entire_file(strings.concatenate({CORPUS_DIR, "/", file}, a), a)

	if err != nil {
		testing.expectf(t, false, "FAIL cannot read %s: %v", file, err)
		return nil, false
	}

	return strings.split(strings.trim_suffix(string(bytes), "\n"), "\n", a), true
}

// The first differing line, quoted, as describeMismatch reports it: a whole-output dump
// buries the one line that matters.
@(private = "file")
first_difference :: proc(want, got: string) -> string {
	w := strings.split(want, "\n", context.temp_allocator)
	g := strings.split(got, "\n", context.temp_allocator)
	i := 0

	for i < len(w) && i < len(g) && w[i] == g[i] {
		i += 1
	}

	return fmt.tprintf(
		"    first difference at line %d:\n      want: %q\n      got:  %q",
		i + 1,
		w[i] if i < len(w) else "<end of output>",
		g[i] if i < len(g) else "<end of output>",
	)
}
