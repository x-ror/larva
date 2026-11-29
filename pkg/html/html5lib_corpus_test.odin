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
import "core:unicode/utf8"

// The html5lib part of the DOM oracle (tests/dom, CLAUDE.md §6 "Chrome oracle,
// document"), judged in-process: every tree-construction test in the vendored
// tests/dom/html5lib/*.dat is parsed through the entry points `lava html` uses, and its
// two views are compared byte for byte with what Chrome 158 recorded for it in
// tests/dom/html5lib/chrome.jsonl. The CLI path itself stays covered by the hand cases
// that scripts/run-dom-oracle.mjs runs through bin/lava.
//
// The cases are derived from the .dat files here by a mirror of parseDat/caseName/
// generate in scripts/lib/html5lib-corpus.mjs, the one JavaScript implementation the
// recorder and the generator share: the same names (`html5lib-<file>-<NNN>
// [.frag-<context>]`, NNN the test's 1-based place in its file), the same inputs, the
// same tests left out (#script-on, and an input starting with a UTF-8 BOM). Mirrored
// rather than shared because that side is JavaScript and this is the Odin package that
// owns the parser. The count check below is what keeps the two in step — the cases
// derived here, the records Chrome made from the other side's derivation, and the cases
// judged must be one set — with scripts/gen-html5lib-cases.test.mjs holding the other
// side's names to the same records. A change to the derivation is made on both sides.
//
// The known-gap rules are the DOM runner's (judge in scripts/lib/web-oracle.mjs), per
// view: a gap listed in tests/dom/known-gaps.txt must print exactly its pin in
// tests/dom/html5lib/lava-pins.jsonl, a gap whose output changed fails, and a gap that
// now matches Chrome fails until its entry and pin are removed. Every mismatch is one
// `FAIL <case>.<view>` error, in case-name order.

@(private = "file")
CORPUS_DIR :: #directory + "/../../tests/dom/html5lib"
@(private = "file")
KNOWN_GAPS :: #directory + "/../../tests/dom/known-gaps.txt"
// What every corpus case name starts with (GENERATED_PREFIX in scripts/lib/dom-oracle.mjs);
// known-gaps.txt entries without it are the hand cases', the DOM runner's business.
@(private = "file")
CASE_PREFIX :: "html5lib-"
@(private = "file")
UTF8_BOM :: "\xef\xbb\xbf"

// One generated case: its input, and the context element for a fragment test, in
// html5lib's notation (`td`, `svg desc`) — what `lava html --fragment` receives.
@(private = "file")
Corpus_Case :: struct {
	name:         string,
	data:         string,
	fragment:     string,
	has_fragment: bool,
}

@(private = "file")
Corpus_Header :: struct {
	chrome: string,
	date:   string,
	runs:   int,
}

@(private = "file")
Corpus_Recording :: struct {
	name:      string,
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

	cases, left_out := corpus_cases(t, a)
	records := corpus_recordings(t, a)
	pins := corpus_pins(t, a)
	known := corpus_known_gaps(t, a)

	generated := make(map[string]bool, len(cases), a)

	for c in cases {
		generated[c.name] = true
	}

	for name in records {
		if !generated[name] {
			testing.expectf(t, false, "FAIL %s: chrome.jsonl records a case no .dat test generates", name)
		}
	}

	for unit in known {
		name, _ := split_unit(unit)

		if !generated[name] {
			testing.expectf(t, false, "FAIL %s: known-gaps.txt lists a view of no generated case", unit)
		}
	}

	for unit in pins {
		if !known[unit] {
			testing.expectf(t, false, "FAIL %s: lava-pins.jsonl pins a view known-gaps.txt does not list", unit)
		}
	}

	tally: Corpus_Tally
	judged := 0

	for c in cases {
		tree, tree_exit := run_view(c, true)
		markup, markup_exit := run_view(c, false)
		rec, recorded := records[c.name]

		if !recorded {
			testing.expectf(t, false, "FAIL %s.tree: no Chrome recording in chrome.jsonl", c.name)
			testing.expectf(t, false, "FAIL %s.serialize: no Chrome recording in chrome.jsonl", c.name)
			tally.fail += 2
		} else {
			judge_view(t, &tally, c.name, "tree", rec.tree, tree, tree_exit, known, pins)
			judge_view(t, &tally, c.name, "serialize", rec.serialize, markup, markup_exit, known, pins)
		}

		delete(tree)
		delete(markup)
		free_all(context.temp_allocator)
		judged += 1
	}

	log.infof(
		"html5lib corpus: %d pass, %d known, %d fail; %d cases from %d .dat tests (%d left out), %d recordings",
		tally.pass,
		tally.known,
		tally.fail,
		len(cases),
		len(cases) + left_out,
		left_out,
		len(records),
	)
	// Nothing silently skipped: every case the .dat files generate has a recording, and
	// every one was judged on both views.
	views := tally.pass + tally.known + tally.fail
	testing.expectf(
		t,
		len(cases) > 0 && len(cases) == len(records) && judged == len(cases) && views == 2 * judged,
		"corpus counts disagree: %d generated, %d recorded, %d judged, %d views",
		len(cases),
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
run_view :: proc(c: Corpus_Case, tree: bool) -> (stdout: string, exit: int) {
	p: Parser
	defer destroy(&p)
	data := transmute([]byte)c.data
	root: Node
	ok: bool

	if c.has_fragment {
		root, ok = parse_fragment(&p, c.fragment, data)
	} else {
		ok = init(&p) && parse_all(&p, data)
		root = document(&p)
	}

	out: string

	if ok {
		switch {
		case tree:
			out, ok = dump_tree(root)
		case c.has_fragment:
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

// Every case the vendored .dat files generate, sorted by name as the DOM runner orders
// them, and how many tests were left out. A .dat file that is not valid UTF-8 fails:
// the generator reads it as a string, replacing what does not decode, so the two
// derivations would hand the parser different bytes.
@(private = "file")
corpus_cases :: proc(t: ^testing.T, a: runtime.Allocator) -> (cases: [dynamic]Corpus_Case, left_out: int) {
	cases = make([dynamic]Corpus_Case, a)
	entries, err := os.read_all_directory_by_path(CORPUS_DIR, a)

	if err != nil {
		testing.expectf(t, false, "FAIL cannot list %s: %v", CORPUS_DIR, err)
		return
	}

	files := make([dynamic]string, a)

	for e in entries {
		if strings.has_suffix(e.name, ".dat") {
			append(&files, e.name)
		}
	}

	slice.sort(files[:])
	seen := make(map[string]bool, a)

	for file in files {
		bytes, read_err := os.read_entire_file(strings.concatenate({CORPUS_DIR, "/", file}, a), a)

		if read_err != nil {
			testing.expectf(t, false, "FAIL cannot read %s: %v", file, read_err)
			continue
		}

		text := string(bytes)

		if !utf8.valid_string(text) {
			testing.expectf(t, false, "FAIL %s is not valid UTF-8; the generator would decode it differently", file)
			continue
		}

		stem := strings.to_lower(strings.trim_suffix(file, ".dat"), a)
		tests, ok := parse_dat(text, a)

		if !ok {
			testing.expectf(t, false, "FAIL %s: a test has no #errors or no #document", file)
			continue
		}

		for test, i in tests {
			name := fmt.aprintf("%s%s-%03d", CASE_PREFIX, stem, i + 1, allocator = a)

			if test.has_fragment {
				context_name, _ := strings.replace(test.fragment, " ", "-", 1, a)
				name = strings.concatenate({name, ".frag-", context_name}, a)
			}

			// html5lib-corpus.mjs generate(): scripting-on tests and BOM-led inputs
			// are left out before the duplicate check.
			if test.script_on || strings.has_prefix(test.data, UTF8_BOM) {
				left_out += 1
				continue
			}

			if seen[name] {
				testing.expectf(t, false, "FAIL %s: two tests name %s", file, name)
				continue
			}

			seen[name] = true
			append(
				&cases,
				Corpus_Case{name = name, data = test.data, fragment = test.fragment, has_fragment = test.has_fragment},
			)
		}
	}

	slice.sort_by(cases[:], proc(x, y: Corpus_Case) -> bool {
		return x.name < y.name
	})
	return
}

@(private = "file")
Dat_Test :: struct {
	data:         string,
	fragment:     string,
	has_fragment: bool,
	script_on:    bool,
}

// parseDat in scripts/lib/html5lib-corpus.mjs, line for line: a test starts at a `#data`
// line at the top of the file or after a blank line; in the data only `#errors` ends
// it; the first line under #document-fragment is the context. ok false for a test
// missing #errors or #document, as parseDat throws.
@(private = "file")
parse_dat :: proc(text: string, a: runtime.Allocator) -> (tests: [dynamic]Dat_Test, ok: bool) {
	tests = make([dynamic]Dat_Test, a)
	lines := strings.split(text, "\n", a)
	open := false
	cur: Dat_Test
	data := make([dynamic]string, a)
	section := ""
	seen_errors, seen_document := false, false

	close_test :: proc(
		tests: ^[dynamic]Dat_Test,
		cur: ^Dat_Test,
		data: ^[dynamic]string,
		seen_errors, seen_document: bool,
		a: runtime.Allocator,
	) -> bool {
		if !seen_errors || !seen_document {
			return false
		}

		cur.data = strings.join(data[:], "\n", a)
		append(tests, cur^)
		return true
	}

	for line, i in lines {
		if line == "#data" && (i == 0 || lines[i - 1] == "") {
			if open && !close_test(&tests, &cur, &data, seen_errors, seen_document, a) {
				return
			}

			open = true
			cur = {}
			clear(&data)
			section = "#data"
			seen_errors, seen_document = false, false
			continue
		}

		if !open {
			if line == "" {
				continue
			}

			return
		}

		// The section lines of tree-construction/README.md; in the data only #errors ends
		// it, and once in #document nothing does (a node's text may look like a section).
		starts := false

		if section == "#data" {
			starts = line == "#errors"
		} else if section != "#document" {
			switch line {
			case "#data", "#errors", "#new-errors", "#document-fragment", "#script-off", "#script-on", "#document":
				starts = true
			}
		}

		if starts {
			section = line

			switch line {
			case "#errors":
				seen_errors = true
			case "#document":
				seen_document = true
			case "#script-on":
				cur.script_on = true
			case "#script-off":
				cur.script_on = false
			}

			continue
		}

		if section == "#data" {
			append(&data, line)
		} else if section == "#document-fragment" && !cur.has_fragment {
			cur.fragment = line
			cur.has_fragment = true
		}
	}

	if open && !close_test(&tests, &cur, &data, seen_errors, seen_document, a) {
		return
	}

	return tests, true
}

// chrome.jsonl: a header line naming the Chrome build, then one record per case.
@(private = "file")
corpus_recordings :: proc(t: ^testing.T, a: runtime.Allocator) -> map[string]Corpus_Recording {
	records := make(map[string]Corpus_Recording, a)
	lines, ok := jsonl_lines(t, "chrome.jsonl", a)

	if !ok || len(lines) == 0 {
		testing.expect(t, false, "FAIL chrome.jsonl has no header line")
		return records
	}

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

		if rec.name in records {
			testing.expectf(t, false, "FAIL %s: recorded twice in chrome.jsonl", rec.name)
			continue
		}

		records[rec.name] = rec
	}

	return records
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

@(private = "file")
split_unit :: proc(unit: string) -> (name, view: string) {
	dot := strings.last_index_byte(unit, '.')

	if dot < 0 {
		return unit, ""
	}

	return unit[:dot], unit[dot + 1:]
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
