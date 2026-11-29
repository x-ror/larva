#+build linux
package larva_html

import "core:c"
import "core:mem"
import "core:strings"
import "core:testing"

// What the tests/dom oracle cannot see about the tree read API and the serializer
// (CLAUDE.md §6): that the Odin mirror of lexbor's structs still has lexbor's layout,
// that a read never goes through the wrong struct, and which allocator the markup
// lands in. Every assertion on the markup's bytes lives in tests/dom, against Chrome.

// The mirror (layout.odin) is only as good as its agreement with the lexbor that was
// compiled: a field lexbor adds or moves turns every plain load into a read of the
// wrong word. The numbers come from the C compiler through the shim, never from a copy
// here, and the check runs both ways — an entry either side lacks fails too.
@(test)
layout_mirror_matches_the_shim :: proc(t: ^testing.T) {
	n: c.size_t
	table := larva_html_layout(&n)
	testing.expect(t, table != nil && n > 0, "the shim exported no layout table")

	ours := layout_entries()
	seen := make(map[string]bool, context.temp_allocator)

	for e in table[:n] {
		name := string(e.name)
		seen[name] = true
		value, found := ours[name]

		if !found {
			testing.expectf(t, false, "%s: the shim lays it out, the mirror has no entry", name)
			continue
		}

		testing.expectf(t, value == uintptr(e.value), "%s: lexbor %d, mirror %d", name, e.value, value)
	}

	for name in ours {
		testing.expectf(t, seen[name], "%s: the mirror has it, the shim does not check it", name)
	}
}

// The parts of a name a namespaced attribute has: DOM's prefix and localName, and the
// qualified name serialization writes. An unadjusted `xlink:href` on an HTML element is
// one name in no namespace, prefix and all.
@(test)
attribute_names_split_only_when_namespaced :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, `<p xlink:href=1></p><svg xlink:href=2 xmlns=3 xmlns:xlink=4 xml:lang=5></svg>`)
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)

	a := first_attr(first(t, &s, &p, "p"))
	testing.expectf(
		t,
		attr_namespace(a) == .None && attr_prefix(a) == "" && attr_local_name(a) == "xlink:href",
		"xlink:href on <p>: %v %q %q",
		attr_namespace(a),
		attr_prefix(a),
		attr_local_name(a),
	)

	Want :: struct {
		ns:                   Namespace,
		prefix, local, qname: string,
	}
	want := [?]Want {
		{.XLink, "xlink", "href", "xlink:href"},
		{.XMLNS, "", "xmlns", "xmlns"},
		{.XMLNS, "xmlns", "xlink", "xmlns:xlink"},
		{.XML, "xml", "lang", "xml:lang"},
	}
	a = first_attr(first(t, &s, &p, "svg"))

	for w in want {
		got := Want{attr_namespace(a), attr_prefix(a), attr_local_name(a), attr_qualified_name(a)}
		testing.expectf(t, got == w, "want %v got %v", w, got)
		a = next_attr(a)
	}

	testing.expect(t, a == nil, "a fifth attribute on <svg>")
	testing.expect(t, attr_prefix(nil) == "" && attr_qualified_name(nil) == "", "a nil attribute has a name")
}

// The markup is the caller's: allocated in the allocator passed, every byte of it freed
// by deleting the string. A refused allocation answers ok false with nothing left
// behind, never a truncated string — the same contract outer_html had with lexbor's
// serializer, which outer_html_reports_a_refused_allocation pins for one element.
@(test)
serialize_allocates_only_through_the_callers_allocator :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, strings.repeat("<p title=\"a&b\">x&nbsp;y</p>", 300, context.temp_allocator))

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	markup, ok := serialize(&p, mem.tracking_allocator(&track))
	testing.expect(t, ok, "serialize failed")
	testing.expectf(t, len(track.allocation_map) == 1, "%d live allocations behind one string", len(track.allocation_map))
	testing.expect(t, raw_data(markup) in track.allocation_map, "the markup is not the allocation the tracker saw")
	delete(markup, mem.tracking_allocator(&track))
	testing.expectf(t, len(track.allocation_map) == 0, "%d allocations left after delete", len(track.allocation_map))

	lim := Capped {
		backing = mem.tracking_allocator(&track),
		limit   = 1024,
	}
	markup, ok = serialize(&p, capped(&lim))
	testing.expectf(t, !ok && markup == "", "a refused allocation gave %d bytes, ok=%v", len(markup), ok)
	testing.expectf(t, len(track.allocation_map) == 0, "a refused serialize left %d allocations", len(track.allocation_map))
}

// A tree nested deeper than any thread's stack serializes whole (#183): lexbor nests
// as deep as the input does, and a page script can build any depth. The walk must not
// take stack per level — `<template>`×200000 used to SIGSEGV the process, a template's
// content being the one level the serializer recursed into. Chrome serializes such a
// tree in full (50000 levels recorded in 7 ms, Chrome 158); the bytes at a depth Chrome
// can record are tests/dom/cases/dom-deep-nesting.page's.
@(test)
deep_trees_serialize_without_recursion :: proc(t: ^testing.T) {
	DEPTH :: 500_000
	SHELL :: len("<html><head></head><body></body></html>")

	cases := [?]struct {
		unit, closing: string,
	} {
		{"<template>", "</template>"},
		{"<div>", "</div>"},
		{"<template><div>", "</div></template>"},
		{"<div><template>", "</template></div>"},
	}

	for c in cases {
		p: Parser
		parse(t, &p, strings.repeat(c.unit, DEPTH, context.temp_allocator))
		markup, ok := serialize(&p)
		want := DEPTH * (len(c.unit) + len(c.closing)) + SHELL
		testing.expectf(t, ok && len(markup) == want, "%s x%d: ok=%v, %d bytes, want %d", c.unit, DEPTH, ok, len(markup), want)
		delete(markup)
		destroy(&p)
	}
}

// The tree dump (`lava html --tree`, `lava page --tree`) walks the same deep trees; it
// used to recurse once per level and crashed at 50000 nested `<div>`. Its output grows
// with depth squared (two spaces of indent per level), so the test does not let it
// finish: an allocator capped at 1 MB refuses the dump long before the bottom, which
// the walk must report as ok false. That it also stops there is
// a_refused_dump_stops_walking's; without it this test does not end.
@(test)
deep_trees_dump_without_recursion :: proc(t: ^testing.T) {
	DEPTH :: 500_000

	for unit in ([?]string{"<div>", "<template>", "<template><div>"}) {
		p: Parser
		parse(t, &p, strings.repeat(unit, DEPTH, context.temp_allocator))

		lim := Capped {
			backing = context.allocator,
			limit   = 1 << 20,
		}
		dump, ok := dump_tree(document(&p), capped(&lim))
		testing.expectf(t, !ok && dump == "", "%s x%d under a 1 MB cap: ok=%v, %d bytes", unit, DEPTH, ok, len(dump))
		destroy(&p)
	}
}

// A refused dump stops walking, rather than visiting the rest of the tree with every
// write refused: the same ok false, after O(depth²) work, which is a hang at 500000
// levels. Counted at a depth where a walk that does not stop still ends: 5000 `<div>`
// under a 64 KB cap are first refused around level 250, the rest of that one node's
// line costs a few hundred more refusals, and a walk that goes on costs millions.
@(test)
a_refused_dump_stops_walking :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, strings.repeat("<div>", 5000, context.temp_allocator))

	lim := Capped {
		backing = context.allocator,
		limit   = 64 << 10,
	}
	dump, ok := dump_tree(document(&p), capped(&lim))
	testing.expectf(t, !ok && dump == "", "<div> x5000 under a 64 KB cap: ok=%v, %d bytes", ok, len(dump))
	testing.expectf(
		t,
		lim.refused > 0 && lim.refused < 1000,
		"the dump went on after its first refused write: %d refusals",
		lim.refused,
	)
}
