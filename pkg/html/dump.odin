package larva_html

import "core:strings"

// The builder is bound to its allocator, so a write can fail by running out; every
// write goes through `put`, which records the failure. A dump with a failure is never
// returned, so `put` does not also skip the writes after one: the walk stops at the
// next node instead, which is the one place that keeps a refused dump from going on
// down the tree (deep_trees_dump_without_recursion counts the refusals).
@(private = "file")
Dump :: struct {
	b:      ^strings.Builder,
	failed: bool,
}

// dump_tree returns the html5lib-format dump of `node`'s children — of its content's
// children when `node` is a template element: the tree view of the tests/dom oracle,
// which Chrome produces with dumpTree in scripts/lib/dom-oracle.mjs. That function's
// comment is the format's definition; the two must print the same bytes for the same
// tree, and the suite checks that they do.
//
// Returns:
//   ok false when a node cannot be dumped (one an HTML parser does not produce) or
//   the dump cannot be allocated — never a truncated dump.
// Chrome:
//   recorded per case in tests/dom/cases/*.expected and tests/dom/html5lib/chrome.jsonl
//   (`tree`); verified there. A template context's fragment (parse_fragment with
//   `template`) dumps what `el.innerHTML = …` put in the element's content, as Chrome
//   158 recorded for html5lib-template-109.frag-template: its own child list is empty,
//   and dumping that printed an empty tree, which Chrome's dump matched until both
//   walked the content.
// Deviates:
//   From html5lib's own format, not from Chrome: attributes print in the element's
//   order instead of sorted, because the order is observable and the parser must
//   reproduce it. tests/dom/cases/attr-order-duplicates.html pins it.
dump_tree :: proc(node: Node, allocator := context.allocator) -> (dump: string, ok: bool) {
	b := strings.builder_make(allocator)
	d := Dump {
		b = &b,
	}

	// A template's parsed children are in its content, a separate tree (serialize.odin's
	// write_children takes the same turn).
	container := node

	if content := template_content(node); content != nil {
		container = content
	}

	if !walk(&d, container) || d.failed {
		strings.builder_destroy(&b)
		return "", false
	}

	return strings.to_string(b), true
}

// walk dumps what is under `container`, in tree order with a template's content before
// its own children. Like serialize.odin's write_children it keeps no stack — down
// through first_child (and template_content), back up through parent (and
// template_host) — because a tree can be deeper than any thread's stack: the walk
// recursed once per level until #183, and `lava html --tree` crashed at 50000 nested
// `<div>` (deep_trees_dump_without_recursion). It stops at the first refused write.
@(private = "file")
walk :: proc(d: ^Dump, container: Node) -> bool {
	n := first_child(container)
	depth := 0

	for n != nil && !d.failed {
		dump_node(d, n, depth) or_return

		// Down: into the content first, under its `content` line two levels deeper,
		// then into the element's own children.
		if node_type(n) == .Element {
			if first := first_child(template_content(n)); first != nil {
				n = first
				depth += 2
				continue
			}
		}

		if first := first_child(n); first != nil {
			n = first
			depth += 1
			continue
		}

		// Across, or up to the first ancestor with a next sibling. Leaving a template's
		// content lands on the template, whose own children come next.
		for {
			if next := next_sibling(n); next != nil {
				n = next
				break
			}

			up := parent(n)

			if up == container || up == nil {
				return true
			}

			if host := template_host(up); host != nil {
				depth -= 2
				n = host

				if first := first_child(host); first != nil {
					n = first
					depth += 1
					break
				}

				continue
			}

			depth -= 1
			n = up
		}
	}

	return true
}

// dump_node writes `node`'s own lines: the node, an element's attributes, a template's
// `content` line. False for a node an HTML parser does not produce.
@(private = "file")
dump_node :: proc(d: ^Dump, node: Node, depth: int) -> bool {
	#partial switch node_type(node) {
	case .Element:
		ns := namespace_of(node)
		prefix: string
		#partial switch ns {
		case .HTML:
			prefix = ""
		case .SVG:
			prefix = "svg "
		case .MathML:
			prefix = "math "
		case:
			return false
		}
		line(d, depth, "<", prefix, local_name(node), ">")

		for a := first_attr(node); a != nil; a = next_attr(a) {
			attr_prefix: string
			#partial switch attr_namespace(a) {
			case .None:
				attr_prefix = ""
			case .XLink:
				attr_prefix = "xlink "
			case .XML:
				attr_prefix = "xml "
			case .XMLNS:
				attr_prefix = "xmlns "
			case:
				return false
			}
			line(d, depth + 1, attr_prefix, attr_local_name(a), "=\"", attr_value(a), "\"")
		}

		if template_content(node) != nil {
			line(d, depth + 1, "content")
		}
	case .Text:
		data, _ := char_data(node)
		line(d, depth, "\"", data, "\"")
	case .Comment:
		data, _ := char_data(node)
		line(d, depth, "<!-- ", data, " -->")
	case .Processing_Instruction:
		// html5lib's `<?target data>`. lexbor's parser makes a bogus comment of
		// `<?php x ?>` where Chrome 158's makes a processing instruction; printed, so
		// the difference shows in the tree view as one line.
		data, _ := char_data(node)
		line(d, depth, "<?", pi_target(node), " ", data, ">")
	case .CDATA_Section:
		// Not in html5lib's format: Chrome's parser makes a CDATA section in foreign
		// content a Text node. Printed rather than refused, so a parser that keeps the
		// section shows as a one-line difference instead of a failed dump.
		data, _ := char_data(node)
		line(d, depth, "<![CDATA[", data, "]]>")
	case .Document_Type:
		name, public_id, system_id, _ := doctype(node)

		if public_id != "" || system_id != "" {
			line(d, depth, "<!DOCTYPE ", name, " \"", public_id, "\" \"", system_id, "\">")
		} else {
			line(d, depth, "<!DOCTYPE ", name, ">")
		}
	case:
		return false
	}

	return true
}

// `| `, two spaces per level, the parts, a newline.
@(private = "file")
line :: proc(d: ^Dump, depth: int, parts: ..string) {
	put(d, "| ")

	for _ in 0 ..< depth {
		put(d, "  ")
	}

	for s in parts {
		put(d, s)
	}

	put(d, "\n")
}

@(private = "file")
put :: proc(d: ^Dump, s: string) {
	if n, err := strings.write_string(d.b, s); err != nil || n != len(s) {
		d.failed = true
	}
}
