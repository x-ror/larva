#+build linux
package larva_html

import "base:runtime"
import "core:strings"
import "core:testing"

// What no oracle can see (CLAUDE.md §6): which allocator a callback grows through, what a
// refused allocation leaves behind, what a read asked of the wrong kind of node answers,
// and how a fragment parse ends. How documents parse and serialize is Chrome's: tests/dom
// and the html5lib corpus.

// Capped is an allocator that refuses any single request above `limit` bytes.
@(private)
Capped :: struct {
	backing: runtime.Allocator,
	limit:   int,
	refused: int, // requests over `limit` so far
}

// `<script src>` has a src attribute: a browser treats the script as external (and
// fails to fetch it), it does not run the element's text. lexbor's own getter answers
// NULL for a valueless attribute, the same as for an absent one.
@(test)
attr_without_a_value_is_present :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, `<script id=a src></script><script id=b async src="a.js"></script><p id=c title="">x</p>`)
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)

	a := first(t, &s, &p, "#a")
	v, ok := attr_view(a, "src")
	testing.expectf(t, ok && v == "", "valueless src: want (\"\", true) got (%q, %v)", v, ok)
	_, ok = attr_view(a, "async")
	testing.expect(t, !ok, "absent attribute reported present")

	b := first(t, &s, &p, "#b")
	v, ok = attr_view(b, "async")
	testing.expectf(t, ok && v == "", "valueless async: want (\"\", true) got (%q, %v)", v, ok)
	v, ok = attr_view(b, "src")
	testing.expectf(t, ok && v == "a.js", "src with a value: got (%q, %v)", v, ok)

	v, ok = attr_view(first(t, &s, &p, "#c"), "title")
	testing.expectf(t, ok && v == "", "empty-string title: got (%q, %v)", v, ok)
}

// append stores as much as fits before reporting that it could not grow; write must not
// let that prefix through, or the parser sees text the caller was told was refused.
@(test)
refused_write_leaves_nothing_behind :: proc(t: ^testing.T) {
	lim := Capped {
		backing = context.allocator,
		limit   = 64,
	}
	p: Parser
	testing.expect(t, init(&p, capped(&lim)), "init failed")
	defer destroy(&p)
	feed(&p, transmute([]byte)string("<body><script>s</script><p>tail</p>"))
	finish(&p)
	_, status := pump(&p)
	testing.expectf(t, status == .Script, "want .Script got %v", status)

	// Four bytes in a buffer of eight: room for a prefix of the next write.
	testing.expect(t, write(&p, "abcd"), "a write that fits was refused")
	before := len(p.written.buf)
	big := strings.repeat("Z", 500, context.temp_allocator)
	refused := !write(&p, big)
	// The bytes first: this is the assertion the test is named for, and the runner's
	// summary line carries only the first failure.
	testing.expectf(t, len(p.written.buf) == before, "refused write left %d bytes behind", len(p.written.buf) - before)
	testing.expect(t, refused, "a write the allocator refused reported success")
	testing.expectf(t, p.ins == before, "refused write moved the insertion point to %d", p.ins)
}

// A zero-value `out` has no allocator yet, and its first append runs inside lexbor's
// callback: it must still end up in the caller's allocator, not whatever the callback's
// context carries.
@(test)
query_all_grows_out_in_the_callers_allocator :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, `<p>1</p><p>2</p><p>3</p>`)
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)
	sel, _ := compile(&s, "p")
	defer selector_destroy(&sel)

	lim := Capped {
		backing = context.allocator,
		limit   = 1 << 20,
	}
	context.allocator = capped(&lim)
	out: [dynamic]Node
	defer delete(out)
	testing.expect(t, query_all(&s, document(&p), sel, &out), "query_all failed")
	testing.expectf(t, len(out) == 3, "want 3 matches got %d", len(out))
	testing.expect(t, out.allocator.data == rawptr(&lim), "out is not bound to the caller's allocator")
}

@(test)
query_all_reports_a_refused_allocation :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, strings.repeat("<p>x</p>", 500, context.temp_allocator))
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)
	sel, _ := compile(&s, "p")
	defer selector_destroy(&sel)

	lim := Capped {
		backing = context.allocator,
		limit   = 256, // 32 nodes
	}
	out := make([dynamic]Node, capped(&lim))
	defer delete(out)
	ok := query_all(&s, document(&p), sel, &out)
	testing.expectf(t, !ok, "query_all reported success with %d of 500 matches", len(out))
}

// Truncated markup with ok true is worse than a failure: the caller cannot tell.
@(test)
outer_html_reports_a_refused_allocation :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, strings.repeat("<p>x</p>", 500, context.temp_allocator))
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)
	body := first(t, &s, &p, "body")

	lim := Capped {
		backing = context.allocator,
		limit   = 2048,
	}
	markup, ok := outer_html(body, capped(&lim))
	testing.expectf(
		t,
		!ok && markup == "",
		"outer_html returned %d bytes, ok=%v, from an allocator capped at 2048",
		len(markup),
		ok,
	)

	whole, whole_ok := outer_html(body)
	defer delete(whole)
	testing.expectf(
		t,
		whole_ok && len(whole) == 500 * len("<p>x</p>") + len("<body></body>"),
		"uncapped outer_html: %d bytes",
		len(whole),
	)
}

// The tree read API answers its zero value for a node of the wrong kind, and for nil,
// instead of reading it through the wrong lexbor struct: only an element has a name and
// an attribute list (attr on the Document segfaulted before the shim checked the node
// type), and an element's first words after the node are name ids, which char_data
// would read as a (pointer, length) pair. The oracle (tests/dom) only ever asks the right
// node, so every kind is asked every element read here, and the right kinds still answer.
@(test)
tree_read_on_the_wrong_node_kind_is_empty :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	parse(t, &p, `<!DOCTYPE html><p a=1>text<!--c--></p>`)
	s: Selectors
	testing.expect(t, selectors_init(&s), "no selector engine")
	defer selectors_destroy(&s)

	para := first(t, &s, &p, "p")
	txt := first_child(para)
	doc := document(&p)
	dt := first_child(doc)
	testing.expectf(t, node_type(txt) == .Text, "first child of <p> is %v", node_type(txt))
	testing.expectf(t, node_type(dt) == .Document_Type, "first child of the Document is %v", node_type(dt))

	Kind :: struct {
		name: string,
		node: Node,
	}
	others := [?]Kind {
		{"a text node", txt},
		{"a comment", next_sibling(txt)},
		{"a doctype", dt},
		{"the Document", doc},
		{"a nil node", nil},
	}
	for k in others {
		testing.expectf(t, first_attr(k.node) == nil, "%s answered an attribute list", k.name)
		_, has := attr_view(k.node, "a")
		testing.expectf(t, !has, "%s answered an attribute lookup", k.name)
		testing.expectf(
			t,
			local_name(k.node) == "" && qualified_name(k.node) == "" && element_prefix(k.node) == "",
			"%s answered an element name",
			k.name,
		)
		testing.expectf(t, namespace_of(k.node) == .None, "%s answered a namespace", k.name)
		testing.expectf(t, pi_target(k.node) == "", "%s answered a target", k.name)
	}

	for k in ([?]Kind{{"an element", para}, {"a doctype", dt}, {"the Document", doc}, {"a nil node", nil}}) {
		data, ok := char_data(k.node)
		// The length only: a read through the wrong struct leaves `data` pointing nowhere.
		testing.expectf(t, !ok && len(data) == 0, "%s answered character data (%d bytes, %v)", k.name, len(data), ok)
	}

	// The right kinds still answer, so the empty answers above are not a reader that
	// answers nothing at all.
	data, ok := char_data(txt)
	testing.expectf(t, ok && data == "text", "text data: (%q, %v)", data, ok)
	v, has := attr_view(para, "a")
	testing.expectf(t, has && v == "1", "<p a=1> reads (%q, %v)", v, has)
	testing.expectf(t, qualified_name(para) == "p", "<p>'s qualified name is %q", qualified_name(para))
	_, _, _, is_doctype := doctype(txt)
	testing.expect(t, !is_doctype, "a text node answered as a doctype")
	testing.expect(t, template_content(para) == nil, "<p> answered template content")

	testing.expect(t, node_type(nil) == .Undefined, "nil has a node type")
	testing.expect(t, first_child(nil) == nil && next_sibling(nil) == nil, "nil has relatives")
	testing.expect(t, parent(nil) == nil && prev_sibling(nil) == nil && last_child(nil) == nil, "nil has relatives")
	testing.expect(t, parent(doc) == nil, "the Document has a parent")
	testing.expect(t, last_child(txt) == nil, "a text node has a last child")
	testing.expect(t, next_attr(nil) == nil && attr_value(nil) == "", "a nil attribute has a value")
	testing.expect(t, attr_namespace(nil) == .None && attr_local_name(nil) == "", "a nil attribute has a name")
	testing.expect(t, text(nil) == "", "text(nil) is not empty")
	_, ok = outer_html(nil)
	testing.expect(t, !ok, "outer_html(nil) succeeded")
}

// The parse is over when parse_fragment returns: write refuses and pump answers .Done.
// How the context shapes the fragment (`<td>` a cell under a `tr`, dropped under a
// `div`) is the html5lib corpus's, judged against Chrome by html5lib_corpus_matches_chrome.
@(test)
a_fragment_parses_in_its_context :: proc(t: ^testing.T) {
	p: Parser
	defer destroy(&p)
	_, ok := parse_fragment(&p, "tr", transmute([]byte)string("<td>a"))
	testing.expectf(t, ok, "fragment parse failed: %s", error_message(&p))
	testing.expect(t, !write(&p, "<b>"), "write accepted after a fragment parse")
	_, status := pump(&p)
	testing.expectf(t, status == .Done, "pump after a fragment parse: %v", status)
}

// A `svg <name>` / `math <name>` context is an element in that namespace, named as the
// caller spelled it. The corpus sees only the fragment's nodes, never the context element
// itself, so its namespace and the case of `foreignObject` are pinned here. `svg` with no
// space is still an HTML element of that name, as `createElement("svg")` makes one.
@(test)
a_foreign_fragment_context_is_a_foreign_element :: proc(t: ^testing.T) {
	Case :: struct {
		ctx:   string,
		ns:    Namespace,
		local: string,
	}

	for c in ([]Case {
			{"svg foreignObject", .SVG, "foreignObject"},
			{"svg path", .SVG, "path"},
			{"math mi", .MathML, "mi"},
			{"math annotation-xml", .MathML, "annotation-xml"},
			{"svg", .HTML, "svg"},
		}) {
		p: Parser
		root, ok := parse_fragment(&p, c.ctx, transmute([]byte)string("<b>x</b>"))
		testing.expectf(t, ok, "%q: fragment parse failed: %s", c.ctx, error_message(&p))

		if ok {
			testing.expectf(t, namespace_of(root) == c.ns, "%q: context in %v", c.ctx, namespace_of(root))
			testing.expectf(t, local_name(root) == c.local, "%q: context named %q", c.ctx, local_name(root))
		}

		destroy(&p)
	}
}

// html5lib's notation for a foreign context is exactly one space between `svg`/`math`
// and a non-empty name; anything else with a space is refused, not created as an HTML
// element whose name holds a space (which no DOM call can make) or parsed in the wrong
// namespace. An empty name is refused too: lexbor dereferences past it and the process
// dies (SIGSEGV in lxb_dom_document_create_element). The refusal comes before any lexbor
// document exists, so document() stays nil.
@(test)
a_malformed_fragment_context_is_refused :: proc(t: ^testing.T) {
	for ctx in ([]string{"svg ", "math ", " path", "foo bar", "svg a b", "svg  path", "html div", ""}) {
		p: Parser
		root, ok := parse_fragment(&p, ctx, transmute([]byte)string("<b>x</b>"))
		testing.expectf(t, !ok && root == nil, "%q: accepted as a fragment context", ctx)
		testing.expectf(
			t,
			strings.contains(error_message(&p), "`svg <name>` or `math <name>`"),
			"%q: error %q",
			ctx,
			error_message(&p),
		)
		testing.expectf(t, document(&p) == nil, "%q: a lexbor document was created for a refused context", ctx)
		destroy(&p)
	}
}

@(private)
capped :: proc(c: ^Capped) -> runtime.Allocator {
	return {capped_proc, c}
}

@(private = "file")
capped_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	c := cast(^Capped)data

	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > c.limit {
			c.refused += 1
			return nil, .Out_Of_Memory
		}
	}

	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
parse :: proc(t: ^testing.T, p: ^Parser, src: string, on_script: Script_Proc = nil, user: rawptr = nil) {
	ok := init(p) && parse_all(p, transmute([]byte)src, on_script, user)
	testing.expectf(t, ok, "parse failed: %s", error_message(p))
}

@(private)
first :: proc(t: ^testing.T, s: ^Selectors, p: ^Parser, css: string) -> Node {
	sel, ok := compile(s, css)
	testing.expectf(t, ok, "selector %q did not compile", css)
	defer selector_destroy(&sel)
	node, _ := query_first(s, document(p), sel)
	testing.expectf(t, node != nil, "nothing matches %q", css)
	return node
}
