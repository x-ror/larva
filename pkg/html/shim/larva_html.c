#include <lexbor/css/css.h>
#include <lexbor/dom/dom.h>
#include <lexbor/encoding/encoding.h>
#include <lexbor/html/html.h>
#include <lexbor/selectors/selectors.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
	lxb_html_tokenizer_token_f orig;
	void *orig_ctx;
	lxb_html_tree_t *tree;
	lxb_dom_node_t *script;
	size_t closed;
	// The document's own mutation steps, and the copy of them installed in their place,
	// whose `inserted` is larva_inserted: the parser-inserted nodes a MutationObserver
	// sees (larva_html_parse_chunk). Copied rather than named, so whatever steps lexbor
	// gives an HTML document still run first.
	lxb_dom_document_t *doc;
	const lxb_dom_document_mutation_cb_t *base;
	lxb_dom_document_mutation_cb_t mutation;
	// Nodes the parser inserted while `observe` is set, in insertion order, until
	// larva_html_take_inserted hands them out. `parsing` is set only inside lexbor's
	// parse calls, so an insertion a script makes through the DOM is never counted.
	lxb_dom_node_t **inserted;
	size_t inserted_len;
	size_t inserted_cap;
	bool observe;
	bool parsing;
} larva_html_hook;

typedef struct {
	lxb_css_parser_t *parser;
	lxb_selectors_t *selectors;
} larva_css;

// Where larva_html_sniff found the encoding; pkg/html/encoding.odin's Encoding_Source
// mirrors the values.
enum {
	LARVA_ENC_BOM = 1,
	LARVA_ENC_TRANSPORT = 2,
	LARVA_ENC_META = 3,
	LARVA_ENC_DEFAULT = 4,
};

// The namespace of a fragment's context element; pkg/html/parser.odin's Fragment_Namespace
// mirrors the values.
enum {
	LARVA_FRAG_HTML = 0,
	LARVA_FRAG_SVG = 1,
	LARVA_FRAG_MATH = 2,
};

// Exported by lexbor but declared in no public header; lexbor's own foreign-content
// insertion mode (html/tree/insertion_mode/foreign_content.c) declares it the same way.
lxb_status_t lxb_dom_element_qualified_name_set(lxb_dom_element_t *element, const lxb_char_t *prefix, size_t prefix_len,
												const lxb_char_t *lname, size_t lname_len);

// Receives decoded UTF-8; returns false to stop the decode (the sink could not grow).
typedef bool (*larva_html_write_f)(void *ctx, const lxb_char_t *data, size_t len);

typedef bool (*larva_css_found_f)(lxb_dom_node_t *node, void *ctx);

typedef struct {
	larva_css_found_f found;
	void *ctx;
} larva_css_find_ctx;

static lxb_html_token_t *larva_hook_cb(lxb_html_tokenizer_t *tkz, lxb_html_token_t *token, void *ctx) {
	larva_html_hook *h = ctx;

	if (token->tag_id == LXB_TAG_SCRIPT && (token->type & LXB_HTML_TOKEN_TYPE_CLOSE)) {
		lxb_dom_node_t *cur = lxb_html_tree_current_node(h->tree);

		if (cur != NULL && cur->local_name == LXB_TAG_SCRIPT) {
			h->script = cur;
			h->closed++;
		}
	}

	return h->orig(tkz, token, h->orig_ctx);
}

// The document's `inserted` step: lexbor's own, then the node recorded for a
// MutationObserver when the parser inserted it. A node the record cannot grow for is
// dropped from the records, never from the tree.
static lxb_status_t larva_inserted(lxb_dom_node_t *node) {
	larva_html_hook *h = node->owner_document->user;
	lxb_status_t status = LXB_STATUS_OK;

	if (h == NULL) {
		return status;
	}

	if (h->base->inserted != NULL) {
		status = h->base->inserted(node);
	}

	if (!h->parsing || !h->observe || node->owner_document != h->doc) {
		return status;
	}

	if (h->inserted_len == h->inserted_cap) {
		size_t cap = h->inserted_cap == 0 ? 64 : h->inserted_cap * 2;
		lxb_dom_node_t **grown = realloc(h->inserted, cap * sizeof(*grown));

		if (grown == NULL) {
			return status;
		}

		h->inserted = grown;
		h->inserted_cap = cap;
	}

	h->inserted[h->inserted_len++] = node;
	return status;
}

larva_html_hook *larva_html_begin(lxb_html_document_t *doc) {
	if (lxb_html_document_parse_chunk_begin(doc) != LXB_STATUS_OK) {
		return NULL;
	}

	lxb_html_parser_t *parser = doc->dom_document.parser;

	if (parser == NULL || parser->tkz == NULL || parser->tree == NULL) {
		return NULL;
	}

	larva_html_hook *h = calloc(1, sizeof(*h));

	if (h == NULL) {
		return NULL;
	}

	h->orig = parser->tkz->callback_token_done;
	h->orig_ctx = parser->tkz->callback_token_ctx;
	h->tree = parser->tree;
	lxb_html_tokenizer_callback_token_done_set(parser->tkz, larva_hook_cb, h);

	h->doc = &doc->dom_document;
	h->base = doc->dom_document.mutation;
	h->mutation = *h->base;
	h->mutation.inserted = larva_inserted;
	doc->dom_document.mutation = &h->mutation;
	doc->dom_document.user = h;
	return h;
}

// lxb_html_document_parse_chunk with the hook's `parsing` set across it.
lxb_status_t larva_html_parse_chunk(larva_html_hook *h, lxb_html_document_t *doc, const lxb_char_t *data, size_t len) {
	h->parsing = true;
	lxb_status_t status = lxb_html_document_parse_chunk(doc, data, len);
	h->parsing = false;
	return status;
}

// lxb_html_document_parse_chunk_end with the hook's `parsing` set across it: the end of
// the input still inserts what the tokenizer held back (trailing text).
lxb_status_t larva_html_parse_end(larva_html_hook *h, lxb_html_document_t *doc) {
	h->parsing = true;
	lxb_status_t status = lxb_html_document_parse_chunk_end(doc);
	h->parsing = false;
	return status;
}

// Starts or stops recording parser-inserted nodes; stopping drops what was recorded.
void larva_html_observe(larva_html_hook *h, bool on) {
	h->observe = on;

	if (!on) {
		h->inserted_len = 0;
	}
}

// The nodes recorded since the last call, oldest first; valid until the parser runs
// again. The record is emptied.
lxb_dom_node_t **larva_html_take_inserted(larva_html_hook *h, size_t *len) {
	*len = h->inserted_len;
	h->inserted_len = 0;
	return h->inserted;
}

lxb_dom_node_t *larva_html_take_script(larva_html_hook *h, size_t *closed) {
	lxb_dom_node_t *s = h->script;
	*closed = h->closed;
	h->script = NULL;
	h->closed = 0;
	return s;
}

void larva_html_hook_free(larva_html_hook *h) {
	if (h != NULL) {
		free(h->inserted);
	}

	free(h);
}

lxb_dom_node_t *larva_html_document_node(lxb_html_document_t *doc) {
	return lxb_dom_interface_node(doc);
}

void larva_html_text_free(lxb_dom_node_t *node, lxb_char_t *text) {
	if (text != NULL) {
		lxb_dom_document_destroy_text(node->owner_document, text);
	}
}

// The value of attribute `name` on element `node`, or NULL when `node` is not an element
// or has no such attribute. An attribute without a value (`<script async>`) is present
// with an empty value: lexbor's own getter returns NULL for it. Owned by the element.
const lxb_char_t *larva_html_attr(lxb_dom_node_t *node, const lxb_char_t *name, size_t name_len, size_t *len) {
	static const lxb_char_t empty = '\0';

	*len = 0;
	if (node == NULL || node->type != LXB_DOM_NODE_TYPE_ELEMENT) {
		return NULL;
	}

	lxb_dom_attr_t *a = lxb_dom_element_attr_by_name(lxb_dom_interface_element(node), name, name_len);

	if (a == NULL) {
		return NULL;
	}

	const lxb_char_t *v = lxb_dom_attr_value(a, len);
	return v != NULL ? v : &empty;
}

// The layout of the lexbor structs pkg/html/layout.odin mirrors, as this compiler lays
// them out from lexbor's own headers, plus the constants the mirror compares against.
// Odin reads the hot fields (next, parent, type, an attribute's value…) with plain
// loads through that mirror; its test compares every entry here with the mirror's,
// both ways, so a lexbor bump that moves a field fails there rather than in a walk.
typedef struct {
	const char *name;
	size_t value;
} larva_html_layout_entry;

#define LARVA_OFF(key, type, field) {key, offsetof(type, field)}
#define LARVA_VAL(key, v) {key, (size_t)(v)}

static const larva_html_layout_entry larva_layout[] = {
	LARVA_VAL("node.size", sizeof(lxb_dom_node_t)),
	LARVA_OFF("node.local_name", lxb_dom_node_t, local_name),
	LARVA_OFF("node.prefix", lxb_dom_node_t, prefix),
	LARVA_OFF("node.ns", lxb_dom_node_t, ns),
	LARVA_OFF("node.next", lxb_dom_node_t, next),
	LARVA_OFF("node.prev", lxb_dom_node_t, prev),
	LARVA_OFF("node.parent", lxb_dom_node_t, parent),
	LARVA_OFF("node.first_child", lxb_dom_node_t, first_child),
	LARVA_OFF("node.last_child", lxb_dom_node_t, last_child),
	LARVA_OFF("node.user", lxb_dom_node_t, user),
	LARVA_OFF("node.type", lxb_dom_node_t, type),
	LARVA_VAL("node.type.size", sizeof(lxb_dom_node_type_t)),
	LARVA_VAL("str.size", sizeof(lexbor_str_t)),
	LARVA_OFF("str.data", lexbor_str_t, data),
	LARVA_OFF("str.length", lexbor_str_t, length),
	LARVA_OFF("element.first_attr", lxb_dom_element_t, first_attr),
	LARVA_OFF("element.last_attr", lxb_dom_element_t, last_attr),
	LARVA_VAL("attr.size", sizeof(lxb_dom_attr_t)),
	LARVA_OFF("attr.value", lxb_dom_attr_t, value),
	LARVA_OFF("attr.next", lxb_dom_attr_t, next),
	LARVA_OFF("attr.prev", lxb_dom_attr_t, prev),
	LARVA_VAL("character_data.size", sizeof(lxb_dom_character_data_t)),
	LARVA_OFF("character_data.data", lxb_dom_character_data_t, data),
	LARVA_VAL("ns.html", LXB_NS_HTML),
	LARVA_VAL("ns.math", LXB_NS_MATH),
	LARVA_VAL("ns.svg", LXB_NS_SVG),
	LARVA_VAL("ns.xlink", LXB_NS_XLINK),
	LARVA_VAL("ns.xml", LXB_NS_XML),
	LARVA_VAL("ns.xmlns", LXB_NS_XMLNS),
	LARVA_VAL("tag.area", LXB_TAG_AREA),
	LARVA_VAL("tag.base", LXB_TAG_BASE),
	LARVA_VAL("tag.basefont", LXB_TAG_BASEFONT),
	LARVA_VAL("tag.bgsound", LXB_TAG_BGSOUND),
	LARVA_VAL("tag.br", LXB_TAG_BR),
	LARVA_VAL("tag.col", LXB_TAG_COL),
	LARVA_VAL("tag.embed", LXB_TAG_EMBED),
	LARVA_VAL("tag.frame", LXB_TAG_FRAME),
	LARVA_VAL("tag.hr", LXB_TAG_HR),
	LARVA_VAL("tag.iframe", LXB_TAG_IFRAME),
	LARVA_VAL("tag.img", LXB_TAG_IMG),
	LARVA_VAL("tag.input", LXB_TAG_INPUT),
	LARVA_VAL("tag.keygen", LXB_TAG_KEYGEN),
	LARVA_VAL("tag.link", LXB_TAG_LINK),
	LARVA_VAL("tag.meta", LXB_TAG_META),
	LARVA_VAL("tag.noembed", LXB_TAG_NOEMBED),
	LARVA_VAL("tag.noframes", LXB_TAG_NOFRAMES),
	LARVA_VAL("tag.param", LXB_TAG_PARAM),
	LARVA_VAL("tag.plaintext", LXB_TAG_PLAINTEXT),
	LARVA_VAL("tag.script", LXB_TAG_SCRIPT),
	LARVA_VAL("tag.source", LXB_TAG_SOURCE),
	LARVA_VAL("tag.style", LXB_TAG_STYLE),
	LARVA_VAL("tag.template", LXB_TAG_TEMPLATE),
	LARVA_VAL("tag.track", LXB_TAG_TRACK),
	LARVA_VAL("tag.wbr", LXB_TAG_WBR),
	LARVA_VAL("tag.xmp", LXB_TAG_XMP),
	LARVA_VAL("type.undef", LXB_DOM_NODE_TYPE_UNDEF),
	LARVA_VAL("type.element", LXB_DOM_NODE_TYPE_ELEMENT),
	LARVA_VAL("type.attribute", LXB_DOM_NODE_TYPE_ATTRIBUTE),
	LARVA_VAL("type.text", LXB_DOM_NODE_TYPE_TEXT),
	LARVA_VAL("type.cdata_section", LXB_DOM_NODE_TYPE_CDATA_SECTION),
	LARVA_VAL("type.processing_instruction", LXB_DOM_NODE_TYPE_PROCESSING_INSTRUCTION),
	LARVA_VAL("type.comment", LXB_DOM_NODE_TYPE_COMMENT),
	LARVA_VAL("type.document", LXB_DOM_NODE_TYPE_DOCUMENT),
	LARVA_VAL("type.document_type", LXB_DOM_NODE_TYPE_DOCUMENT_TYPE),
	LARVA_VAL("type.document_fragment", LXB_DOM_NODE_TYPE_DOCUMENT_FRAGMENT),
};

const larva_html_layout_entry *larva_html_layout(size_t *count) {
	*count = sizeof(larva_layout) / sizeof(larva_layout[0]);
	return larva_layout;
}

// The accessors behind node.odin that are not a mirrored field: each answers NULL for
// a node of the wrong kind rather than reading through the wrong struct. Strings are
// owned by the document.

// A template's content fragment, which holds what the parser put "inside" it; the
// element itself has no children.
lxb_dom_node_t *larva_html_template_content(lxb_dom_node_t *node) {
	if (node == NULL || node->type != LXB_DOM_NODE_TYPE_ELEMENT || node->local_name != LXB_TAG_TEMPLATE ||
		node->ns != LXB_NS_HTML) {
		return NULL;
	}

	lxb_dom_document_fragment_t *content = lxb_html_interface_template(node)->content;
	return content != NULL ? lxb_dom_interface_node(content) : NULL;
}

// The inverse: the template whose content `node` is, NULL for any other node. The
// fragment is not the template's child (its parent is NULL), so this is the only way
// back up — what lets serialize.odin and dump.odin walk out of a template's content
// without a stack.
//
// Precondition: `node` is a fragment template_content returned, or not a fragment at
// all. Unlike the accessors around it this one cannot tell a wrong fragment by itself:
// lexbor clones a DOCUMENT_FRAGMENT (DocumentFragment.cloneNode) as a bare
// lxb_dom_node_t (html/interface.c:97 -> dom/interfaces/node.c:121, type copied), so
// ->host on such a clone reads past its allocation, and no field of the bare node tells
// it from a real fragment. Both walks meet it only as an ancestor below their
// container, which is always a template's content: they compare with the container
// first, and lexbor never makes a fragment a child (insertion moves its children).
lxb_dom_node_t *larva_html_template_host(lxb_dom_node_t *node) {
	if (node == NULL || node->type != LXB_DOM_NODE_TYPE_DOCUMENT_FRAGMENT) {
		return NULL;
	}

	lxb_dom_node_t *host = lxb_dom_interface_node(lxb_dom_interface_document_fragment(node)->host);

	if (host == NULL || larva_html_template_content(host) != node) {
		return NULL;
	}

	return host;
}

// One part of a doctype: 0 its name, 1 its public id, 2 its system id. NULL when the
// node is not a doctype.
const lxb_char_t *larva_html_doctype_part(lxb_dom_node_t *node, int part, size_t *len) {
	*len = 0;
	if (node == NULL || node->type != LXB_DOM_NODE_TYPE_DOCUMENT_TYPE) {
		return NULL;
	}

	lxb_dom_document_type_t *dt = lxb_dom_interface_document_type(node);
	const lxb_char_t *s;

	switch (part) {
	case 0:
		s = lxb_dom_document_type_name(dt, len);
		break;
	case 1:
		s = lxb_dom_document_type_public_id(dt, len);
		break;
	default:
		s = lxb_dom_document_type_system_id(dt, len);
		break;
	}

	return s != NULL ? s : (const lxb_char_t *)"";
}

// An element named `name` in namespace `ns_link`, whose qualified name keeps the case
// `name` was given in; NULL when lexbor cannot allocate it.
static lxb_dom_element_t *larva_foreign_element(lxb_dom_document_t *doc, const lxb_char_t *name, size_t len,
												const lxb_char_t *ns_link) {
	lxb_dom_element_t *el =
		lxb_dom_element_create(doc, name, len, ns_link, strlen((const char *)ns_link), NULL, 0, NULL, 0, false);

	if (el == NULL) {
		return NULL;
	}

	size_t qlen;
	const lxb_char_t *q = lxb_dom_element_qualified_name(el, &qlen);

	if (q != NULL && qlen == len && memcmp(q, name, len) == 0) {
		return el;
	}

	if (lxb_dom_element_qualified_name_set(el, NULL, 0, name, len) != LXB_STATUS_OK) {
		return NULL;
	}

	return el;
}

// Parses `html` as the children of a `context` element in namespace `ns` (a
// LARVA_FRAG_* value; the fragment parsing algorithm, as innerHTML runs it) into `doc`, a
// fresh document no chunked parse has begun on. Returns the context element, owned by
// `doc`, holding the fragment's nodes as innerHTML leaves them: as its children, or as
// its content for a template; NULL on failure.
//
// lexbor parses under a root `html` element of its own and returns that. The nodes are
// moved to the context element because their parent is observable: the serializer
// writes a `<style>` or `<script>` context's text unescaped, as Chrome does, only when
// the text's parent is that element (tests/dom html5lib-tests4-004.frag-style). The
// moves go through lexbor's `_wo_events` list operations: this document has no
// mutation observers, and nothing is destroyed (docs/LARVA.md D2).
//
// A foreign context is made as createElementNS makes one: lexbor keys the element by the
// lowercased tag id, which is what its tree builder's integration-point checks read
// (`foreignObject`, `annotation-xml`), and the caller's spelling becomes the qualified
// name when it differs — the same call lexbor's foreign-content insertion makes to give
// a parsed `foreignObject` its case.
lxb_dom_node_t *larva_html_parse_fragment(lxb_html_document_t *doc, int ns, const lxb_char_t *context,
										  size_t context_len, const lxb_char_t *html, size_t len) {
	lxb_dom_document_t *d = lxb_dom_interface_document(doc);
	lxb_dom_element_t *ctx = NULL;

	switch (ns) {
	case LARVA_FRAG_HTML:
		ctx = lxb_dom_document_create_element(d, context, context_len, NULL);
		break;
	case LARVA_FRAG_SVG:
		ctx = larva_foreign_element(d, context, context_len, (const lxb_char_t *)"http://www.w3.org/2000/svg");
		break;
	case LARVA_FRAG_MATH:
		ctx = larva_foreign_element(d, context, context_len, (const lxb_char_t *)"http://www.w3.org/1998/Math/MathML");
		break;
	}

	if (ctx == NULL) {
		return NULL;
	}

	lxb_dom_node_t *root = lxb_html_document_parse_fragment(doc, ctx, html, len);

	if (root == NULL) {
		return NULL;
	}

	lxb_dom_node_t *to = lxb_dom_interface_node(ctx);
	lxb_dom_node_t *content = larva_html_template_content(to);

	if (content != NULL) {
		to = content;
	}

	while (root->first_child != NULL) {
		lxb_dom_node_t *n = root->first_child;
		lxb_dom_node_remove_wo_events(n);
		lxb_dom_node_insert_child_wo_events(to, n);
	}

	return lxb_dom_interface_node(ctx);
}

// --- DOM mutation (stage 4, pkg/html/mutate.odin) ---
//
// One rule runs through all of these: a node is NEVER destroyed while its document
// lives. A JS wrapper may hold any node a script ever saw (docs/LARVA.md decision 4), so
// removing, replacing or overwriting children only detaches them; their memory goes with
// the document. lexbor's own conveniences that destroy (lxb_dom_node_text_content_set,
// lxb_dom_node_replace_all, lxb_html_element_inner_html_set) are therefore not used.

// What a spec mutation answered, as pkg/html/mutate.odin's Mutation_Error numbers it: a
// stable subset of lexbor's lxb_dom_exception_code_t, which is not mirrored.
enum {
	LARVA_MUT_OK = 0,
	LARVA_MUT_HIERARCHY = 1,
	LARVA_MUT_NOT_FOUND = 2,
	LARVA_MUT_NOT_SUPPORTED = 3,
	LARVA_MUT_FAILED = 4,
};

static int larva_mut_code(lxb_dom_exception_code_t ex) {
	switch (ex) {
	case LXB_DOM_EXCEPTION_OK:
		return LARVA_MUT_OK;
	case LXB_DOM_EXCEPTION_HIERARCHY_REQUEST_ERR:
		return LARVA_MUT_HIERARCHY;
	case LXB_DOM_EXCEPTION_NOT_FOUND_ERR:
		return LARVA_MUT_NOT_FOUND;
	case LXB_DOM_EXCEPTION_NOT_SUPPORTED_ERR:
		return LARVA_MUT_NOT_SUPPORTED;
	default:
		return LARVA_MUT_FAILED;
	}
}

// Node.appendChild / insertBefore (`child` NULL appends) with the spec's pre-insertion
// validity checks, which lexbor implements (lxb_dom_node_pre_insert).
int larva_html_insert_before(lxb_dom_node_t *parent, lxb_dom_node_t *node, lxb_dom_node_t *child) {
	return larva_mut_code(lxb_dom_node_insert_before_spec(parent, node, child));
}

int larva_html_remove_child(lxb_dom_node_t *parent, lxb_dom_node_t *child) {
	return larva_mut_code(lxb_dom_node_remove_child(parent, child));
}

int larva_html_replace_child(lxb_dom_node_t *parent, lxb_dom_node_t *node, lxb_dom_node_t *child) {
	return larva_mut_code(lxb_dom_node_replace_child(parent, node, child));
}

// Whether an element's name is in lexbor's static tag table (every HTML element, the
// obsolete ones and SVG/MathML names among them) rather than one interned at parse
// time: the DOM bindings tell an HTMLUnknownElement from a known element by it.
bool larva_html_tag_known(lxb_dom_node_t *node) {
	return node->type == LXB_DOM_NODE_TYPE_ELEMENT && node->local_name < LXB_TAG__LAST_ENTRY;
}

// Detaches `node` from its parent, if it has one (ChildNode.remove()).
void larva_html_detach(lxb_dom_node_t *node) {
	if (node->parent != NULL) {
		lxb_dom_node_remove(node);
	}
}

lxb_dom_node_t *larva_html_create_element(lxb_dom_node_t *doc_node, const lxb_char_t *name, size_t len) {
	lxb_dom_element_t *el = lxb_dom_document_create_element(lxb_dom_interface_document(doc_node), name, len, NULL);
	return el != NULL ? lxb_dom_interface_node(el) : NULL;
}

// `kind` 3 makes a text node, 8 a comment, 11 a document fragment (`data` unused).
lxb_dom_node_t *larva_html_create_node(lxb_dom_node_t *doc_node, int kind, const lxb_char_t *data, size_t len) {
	lxb_dom_document_t *doc = lxb_dom_interface_document(doc_node);
	void *n = NULL;

	switch (kind) {
	case LXB_DOM_NODE_TYPE_TEXT:
		n = lxb_dom_document_create_text_node(doc, data, len);
		break;
	case LXB_DOM_NODE_TYPE_COMMENT:
		n = lxb_dom_document_create_comment(doc, data, len);
		break;
	case LXB_DOM_NODE_TYPE_DOCUMENT_FRAGMENT:
		n = lxb_dom_document_create_document_fragment(doc);
		break;
	}

	return n != NULL ? lxb_dom_interface_node(n) : NULL;
}

lxb_dom_node_t *larva_html_clone(lxb_dom_node_t *node, bool deep) {
	return lxb_dom_node_clone(node, deep);
}

// Node.nodeName: the tag name (uppercase for an HTML element), `#text`, `#comment`,
// `#document`, a doctype's name…
const lxb_char_t *larva_html_node_name(lxb_dom_node_t *node, size_t *len) {
	*len = 0;
	const lxb_char_t *s = lxb_dom_node_name(node, len);
	return s != NULL ? s : (const lxb_char_t *)"";
}

// Sets attribute `name` (already lowercased for an HTML element) to `value`.
bool larva_html_set_attr(lxb_dom_node_t *node, const lxb_char_t *name, size_t name_len, const lxb_char_t *value,
						 size_t value_len) {
	if (node->type != LXB_DOM_NODE_TYPE_ELEMENT) {
		return false;
	}

	return lxb_dom_element_set_attribute(lxb_dom_interface_element(node), name, name_len, value, value_len) != NULL;
}

void larva_html_remove_attr(lxb_dom_node_t *node, const lxb_char_t *name, size_t name_len) {
	if (node->type == LXB_DOM_NODE_TYPE_ELEMENT) {
		lxb_dom_element_remove_attribute(lxb_dom_interface_element(node), name, name_len);
	}
}

// The character data of a text, comment or processing instruction, replaced whole
// (lexbor's replace ignores its offset and count).
bool larva_html_set_data(lxb_dom_node_t *node, const lxb_char_t *data, size_t len) {
	switch (node->type) {
	case LXB_DOM_NODE_TYPE_TEXT:
	case LXB_DOM_NODE_TYPE_COMMENT:
	case LXB_DOM_NODE_TYPE_PROCESSING_INSTRUCTION:
	case LXB_DOM_NODE_TYPE_CDATA_SECTION:
		return lxb_dom_character_data_replace(lxb_dom_interface_character_data(node), data, len, 0, 0) == LXB_STATUS_OK;
	default:
		return false;
	}
}

// Element/DocumentFragment textContent: the children are detached (not destroyed, see
// above) and, for a non-empty string, replaced by one text node.
bool larva_html_set_text_content(lxb_dom_node_t *node, const lxb_char_t *data, size_t len) {
	if (node->type != LXB_DOM_NODE_TYPE_ELEMENT && node->type != LXB_DOM_NODE_TYPE_DOCUMENT_FRAGMENT) {
		return larva_html_set_data(node, data, len);
	}

	lxb_dom_text_t *text = NULL;

	// Created first, so a failed allocation leaves the children where they were.
	if (len > 0) {
		text = lxb_dom_document_create_text_node(node->owner_document, data, len);

		if (text == NULL) {
			return false;
		}
	}

	while (node->first_child != NULL) {
		lxb_dom_node_remove(node->first_child);
	}

	if (text != NULL) {
		lxb_dom_node_insert_child(node, lxb_dom_interface_node(text));
	}

	return true;
}

// Element.innerHTML = html: the fragment parsing algorithm with `node` as the context,
// into `node`'s own document, replacing its children (a template's content).
//
// A parser of its own, not the document's: the document's parser is the one a page is
// still being parsed with while its scripts run (pkg/html Parser pauses there), and
// lexbor's fragment entry points (lxb_html_document_parse_fragment,
// lxb_html_element_inner_html_set) reuse and clean it, which would end that parse. The
// fragment's nodes are allocated from the document's memory (lexbor gives the fragment a
// document that inherits its owner's), so they move into the tree as any other node.
bool larva_html_set_inner_html(lxb_dom_node_t *node, const lxb_char_t *html, size_t len) {
	if (node->type != LXB_DOM_NODE_TYPE_ELEMENT) {
		return false;
	}

	lxb_html_parser_t *parser = lxb_html_parser_create();

	if (parser == NULL) {
		return false;
	}

	if (lxb_html_parser_init(parser) != LXB_STATUS_OK) {
		lxb_html_parser_destroy(parser);
		return false;
	}

	lxb_dom_node_t *root = lxb_html_parse_fragment_by_tag_id(parser, lxb_html_interface_document(node->owner_document),
															 node->local_name, node->ns, html, len);

	if (root == NULL) {
		lxb_html_parser_destroy(parser);
		return false;
	}

	lxb_dom_node_t *to = node;
	lxb_dom_node_t *content = larva_html_template_content(node);

	if (content != NULL) {
		to = content;
	}

	while (to->first_child != NULL) {
		lxb_dom_node_remove(to->first_child);
	}

	while (root->first_child != NULL) {
		lxb_dom_node_t *n = root->first_child;
		lxb_dom_node_remove_wo_events(n);
		lxb_dom_node_insert_child(to, n);
	}

	lxb_html_parser_destroy(parser);
	return true;
}

larva_css *larva_css_create(void) {
	larva_css *e = calloc(1, sizeof(*e));

	if (e == NULL) {
		return NULL;
	}

	e->parser = lxb_css_parser_create();
	e->selectors = lxb_selectors_create();

	if (e->parser == NULL || e->selectors == NULL || lxb_css_parser_init(e->parser, NULL) != LXB_STATUS_OK ||
		lxb_selectors_init(e->selectors) != LXB_STATUS_OK) {
		if (e->selectors != NULL) {
			lxb_selectors_destroy(e->selectors, true);
		}

		if (e->parser != NULL) {
			lxb_css_parser_destroy(e->parser, true);
		}

		free(e);
		return NULL;
	}

	lxb_selectors_opt_set(e->selectors, LXB_SELECTORS_OPT_MATCH_FIRST);
	return e;
}

void larva_css_destroy(larva_css *e) {
	if (e == NULL) {
		return;
	}

	lxb_selectors_destroy(e->selectors, true);
	lxb_css_parser_destroy(e->parser, true);
	free(e);
}

lxb_css_selector_list_t *larva_css_compile(larva_css *e, const lxb_char_t *css, size_t len) {
	lxb_css_selector_list_t *list = lxb_css_selectors_parse(e->parser, css, len);

	if (e->parser->status != LXB_STATUS_OK) {
		lxb_css_selector_list_destroy_memory(list);
		return NULL;
	}

	return list;
}

static lxb_status_t larva_css_found(lxb_dom_node_t *node, lxb_css_selector_specificity_t spec, void *ctx) {
	larva_css_find_ctx *f = ctx;
	return f->found(node, f->ctx) ? LXB_STATUS_STOP : LXB_STATUS_OK;
}

bool larva_css_find(larva_css *e, lxb_dom_node_t *root, const lxb_css_selector_list_t *list, larva_css_found_f found,
					void *ctx) {
	larva_css_find_ctx f = {found, ctx};
	lxb_status_t st = lxb_selectors_find(e->selectors, root, list, larva_css_found, &f);
	return st == LXB_STATUS_OK || st == LXB_STATUS_STOP || st == LXB_STATUS_STOPPED;
}

// The HTML standard's encoding sniffing algorithm (#determining-the-character-encoding),
// the steps a navigation runs, over lexbor's encoding module: a BOM, then the transport
// layer's charset `label` (Content-Type), then the <meta> prescan of the first 1024
// bytes, then the default. `*skip` is how many BOM bytes to drop before decoding.
// NULL only when lexbor could not allocate the prescan's state.
//
// What the spec has between the prescan and the default is left out on purpose: the
// parent document's encoding (an iframe inherits it; tests/dom's recorder makes that
// windows-1252, the default, so it is invisible) and the user's locale and content
// detection, which Chrome 158 does not apply to an unlabeled HTTP page — recorded:
// tests/dom/cases/charset-default-utf8-bytes.nav.html decodes as windows-1252.
const lxb_encoding_data_t *larva_html_sniff(const lxb_char_t *data, size_t len, const lxb_char_t *label,
											size_t label_len, size_t *skip, int *source) {
	*skip = 0;
	lxb_encoding_t bom = lxb_encoding_bom_sniff(data, len);

	if (bom != LXB_ENCODING_DEFAULT) {
		*skip = bom == LXB_ENCODING_UTF_8 ? 3 : 2;
		*source = LARVA_ENC_BOM;
		return lxb_encoding_data(bom);
	}

	// An unknown label is ignored, as if the transport had named none.
	if (label_len > 0) {
		const lxb_encoding_data_t *t = lxb_encoding_data_by_pre_name(label, label_len);

		if (t != NULL) {
			*source = LARVA_ENC_TRANSPORT;
			return t;
		}
	}

	lxb_html_encoding_t em;

	if (lxb_html_encoding_init(&em) != LXB_STATUS_OK) {
		lxb_html_encoding_destroy(&em, false);
		return NULL;
	}

	size_t n = 0;
	const lxb_char_t *name = lxb_html_encoding_prescan(&em, data, data + (len < 1024 ? len : 1024), &n);

	// Chrome 158 goes on looking past the spec's 1024 bytes for as long as the head
	// lasts: a <meta charset> after 1100 bytes of comment, or after 5 KB of <style>, still
	// decides, one after `<body>` does not (charset-meta-late{,-far,-body}.nav). Blink
	// tokenizes up to the first tag that is not head content; the end of the prescan here
	// is the first `<body` instead, a cheaper stand-in that agrees on those recordings
	// and differs on a page with no <body> tag whose late <meta> follows body content.
	if (name == NULL && len > 1024) {
		size_t limit = len;

		for (size_t i = 0; i + 5 <= len; i++) {
			if (data[i] == '<' && (data[i + 1] | 0x20) == 'b' && (data[i + 2] | 0x20) == 'o' &&
				(data[i + 3] | 0x20) == 'd' && (data[i + 4] | 0x20) == 'y') {
				limit = i;
				break;
			}
		}

		if (limit > 1024) {
			lxb_html_encoding_clean(&em);
			name = lxb_html_encoding_prescan(&em, data, data + limit, &n);
		}
	}

	// prescan_validate is the spec's last prescan step: utf-16be/le name UTF-8 there and
	// x-user-defined windows-1252. The name may point into `em`, so validate first.
	const lxb_encoding_data_t *meta = name != NULL ? lxb_encoding_data_prescan_validate(name, n) : NULL;
	lxb_html_encoding_destroy(&em, false);

	if (meta != NULL) {
		*source = LARVA_ENC_META;
		return meta;
	}

	*source = LARVA_ENC_DEFAULT;
	return lxb_encoding_data(LXB_ENCODING_WINDOWS_1252);
}

// The encoding's WHATWG name, as `document.characterSet` reports it (lexbor's table).
const lxb_char_t *larva_html_encoding_name(const lxb_encoding_data_t *enc, size_t *len) {
	*len = strlen((const char *)enc->name);
	return enc->name;
}

// Decodes `data` from `enc` to UTF-8, handing the output to `write` a piece at a time.
// Malformed input decodes to U+FFFD, as the spec's "decode" does; the BOM is the
// caller's to skip (larva_html_sniff says how much). Returns false when `write` refused
// a piece or lexbor's decoder failed.
//
// Two fixed stack buffers, codepoints then UTF-8, rather than an output sized up front:
// the bound on expansion differs per encoding (one windows-1252 byte is up to 3 UTF-8
// bytes, a replacement for one bad byte too), and the sink grows as Odin's allocator
// lets it.
bool larva_html_decode(const lxb_encoding_data_t *enc, const lxb_char_t *data, size_t len, larva_html_write_f write,
					   void *ctx) {
	static const lxb_codepoint_t replacement[] = {LXB_ENCODING_REPLACEMENT_CODEPOINT};
	lxb_codepoint_t cps[1024];
	lxb_char_t out[sizeof(cps) / sizeof(cps[0]) * 4];
	lxb_encoding_decode_t dec;

	if (lxb_encoding_decode_init(&dec, enc, cps, sizeof(cps) / sizeof(cps[0])) != LXB_STATUS_OK ||
		lxb_encoding_decode_replace_set(&dec, replacement, 1) != LXB_STATUS_OK) {
		return false;
	}

	const lxb_char_t *p = data;
	const lxb_char_t *end = data + len;
	bool more = true;
	bool finished = false;

	while (more) {
		lxb_status_t st;

		if (!finished) {
			st = enc->decode(&dec, &p, end);

			if (st == LXB_STATUS_OK) {
				finished = true;
				// The end of input: a sequence left incomplete becomes one U+FFFD.
				st = lxb_encoding_decode_finish(&dec);
			}
		} else {
			st = lxb_encoding_decode_finish(&dec);
		}

		if (st != LXB_STATUS_OK && st != LXB_STATUS_SMALL_BUFFER) {
			return false;
		}

		more = st == LXB_STATUS_SMALL_BUFFER;
		size_t used = 0;

		for (size_t i = 0; i < dec.buffer_used; i++) {
			lxb_char_t *o = out + used;
			lxb_codepoint_t cp = cps[i];

			if (cp < 0x80) {
				o[0] = (lxb_char_t)cp;
				used += 1;
			} else if (cp < 0x800) {
				o[0] = (lxb_char_t)(0xC0 | (cp >> 6));
				o[1] = (lxb_char_t)(0x80 | (cp & 0x3F));
				used += 2;
			} else if (cp < 0x10000) {
				o[0] = (lxb_char_t)(0xE0 | (cp >> 12));
				o[1] = (lxb_char_t)(0x80 | ((cp >> 6) & 0x3F));
				o[2] = (lxb_char_t)(0x80 | (cp & 0x3F));
				used += 3;
			} else {
				o[0] = (lxb_char_t)(0xF0 | (cp >> 18));
				o[1] = (lxb_char_t)(0x80 | ((cp >> 12) & 0x3F));
				o[2] = (lxb_char_t)(0x80 | ((cp >> 6) & 0x3F));
				o[3] = (lxb_char_t)(0x80 | (cp & 0x3F));
				used += 4;
			}
		}

		dec.buffer_used = 0;

		if (used > 0 && !write(ctx, out, used)) {
			return false;
		}
	}

	return true;
}
