#+build linux
package larva_adapters

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import lava "lava:pkg/runtime"

// A crawl job's page actions (#15's actions DSL, cut to an MVP; the wire shape is
// serve_contract.odin's `actions`): an ordered list run after the job's
// `load` (and network-idle) wait and before its selector wait, each on a page that has
// settled from the one before.
//
// The actions themselves are page JS (CRAWL_ACTIONS_HEAD/TAIL), because what they do is
// what page JS can do — find an element, dispatch events at it, set a value — and the
// DOM those calls reach is the one the page's own scripts see. The pacing is native
// (crawl_tick's Actions and Settle phases): the wrapper's completion value is a control
// function the driver calls between ticks, which starts the next action, reports one
// still running, or hands back the results; between two actions the driver ticks the
// page until it settles, which page JS cannot observe from inside (a network-idle
// settle needs the page's in-flight count).
//
// What each action does, and how it differs from Chrome driven by Puppeteer/CDP:
//   click     pointerdown, mousedown, pointerup, mouseup, click on the element, each
//             bubbling, cancelable and composed — PointerEvent/MouseEvent where the
//             page has them, plain Events otherwise (this DOM has neither yet), always
//             isTrusted false. No hover/move events, no focus, no coordinates. A click
//             nobody canceled runs the activation behaviour this stage can: a
//             checkbox/radio toggles `checked` and fires input and change; a link to a
//             fragment of this document or a `javascript:` URL does nothing (the URL is
//             not run); a link elsewhere, or a submit button whose form's `submit` event
//             nobody canceled, is an `unsupported` error — navigation is not followed.
//   fill      sets `value` to the text; type appends it. Then input, change (bubbling).
//             Chrome's typing fires key events per character and change on blur; one
//             input and one change is what a framework listening for either needs.
//   select    finds the <option> whose value (or, lacking one, text) matches, sets the
//             select's `value`, fires input and change. No option is an error.
//   scroll    scrollTo(0, y), or scrollIntoView() on the element; internal/layout's
//             estimated geometry, so a scroll listener sees plausible numbers only.
//   wait      a timer of `ms`.
//   waitFor   polls every CRAWL_WAIT_FOR_POLL_MS until the selector matches, failing
//             after `timeout` (CRAWL_WAIT_FOR_DEFAULT_MS when absent).
//   eval      the script as an async function body; what it returns, JSON-serialized,
//             is the action's `value`.
// A selector is CSS (document.querySelector), or XPath after `xpath=`
// (document.evaluate, FIRST_ORDERED_NODE_TYPE).
//
// Deviates:
//   Everything listed above as not Chrome's; the events are untrusted, which a page
//   that checks isTrusted rejects. Pinned by pkg/adapters/serve_actions_test.odin.

// How long waitFor waits when the action names no timeout, and how often it looks.
@(private = "file")
CRAWL_WAIT_FOR_DEFAULT_MS :: 10_000
@(private = "file")
CRAWL_WAIT_FOR_POLL_MS :: 25

// Actions_Reply is what one call of the control function said.
@(private)
Actions_Reply :: enum {
	// An action is running: a timer or a promise it waits on.
	Pending,
	// It started the next action, which may already be done: call again.
	Started,
	// The action ran; settle the page before the next.
	Step,
	// Every action ran. `results` is the JSON array.
	Done,
	// An action failed; the list stopped there. `message` is its error.
	Failed,
	// An action would navigate.
	Unsupported,
}

// CRAWL_ACTIONS_HEAD and CRAWL_ACTIONS_TAIL wrap the job's actions (a JSON string literal
// of the validated array, between them). The completion value is the control function:
// each call returns undefined while an action runs, "run" when it started the next,
// "step" once (when one finished), and from then on, once the list ends,
// "<done|fail|unsupported>:<message>\n<results JSON>". Each result is serialized when its
// action ends, so an eval value's toJSON runs once, and the whole is escaped to ASCII so
// it can travel as a response header.
@(private = "file")
CRAWL_ACTIONS_HEAD :: `(() => {
  const actions = JSON.parse(`

@(private = "file")
CRAWL_ACTIONS_TAIL :: `
  const results = [];
  let next = 0, state = 0, reply = '';
  const AsyncFunction = (async () => {}).constructor;
  class Unsupported { constructor(m) { this.message = m; } toString() { return this.message; } }
  const describe = (e) => { try { return String(e); } catch { return 'the action threw a value String() rejects'; } };
  const ascii = (s) => s.replace(/[\u007f-\uffff]/g, (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));
  const delay = (ms) => new Promise((r) => setTimeout(r, ms));
  const find = (sel) => sel.startsWith('xpath=')
    ? document.evaluate(sel.slice(6), document, null, 9, null).singleNodeValue
    : document.querySelector(sel);
  const need = (sel) => { const el = find(sel); if (!el) throw 'no element matched ' + sel; return el; };
  const fire = (el, type, init) => {
    const C = type.startsWith('pointer') ? globalThis.PointerEvent
      : (type.startsWith('mouse') || type === 'click') ? globalThis.MouseEvent : undefined;
    const e = typeof C === 'function' ? new C(type, init) : new Event(type, init);
    el.dispatchEvent(e);
    return e;
  };
  const tag = (n) => String(n.localName || n.tagName || '').toLowerCase();
  const attr = (n, name) => n.getAttribute(name);
  const changed = (el) => {
    fire(el, 'input', { bubbles: true, composed: true });
    fire(el, 'change', { bubbles: true });
  };
  const click = (el) => {
    const init = { bubbles: true, cancelable: true, composed: true };
    for (const t of ['pointerdown', 'mousedown', 'pointerup', 'mouseup']) fire(el, t, init);
    const kind = tag(el) === 'input' ? String(attr(el, 'type') || '').toLowerCase() : '';
    const toggles = kind === 'checkbox' || kind === 'radio';
    const was = !!el.checked;
    if (toggles) el.checked = kind === 'radio' ? true : !was;
    if (fire(el, 'click', init).defaultPrevented) { if (toggles) el.checked = was; return; }
    if (toggles) { if (el.checked !== was) changed(el); return; }
    for (let n = el; n && n.nodeType === 1; n = n.parentNode) {
      const t = tag(n);
      if (t === 'a' && attr(n, 'href') !== null) {
        const href = String(n.href);
        const here = String(location.href).split('#')[0];
        if (/^javascript:/i.test(href) || (href.split('#')[0] === here && href.includes('#'))) return;
        throw new Unsupported('navigation is not supported: the click follows a link to ' + href);
      }
      const type = String(attr(n, 'type') || (t === 'button' ? 'submit' : '')).toLowerCase();
      if ((t === 'button' && type === 'submit') || (t === 'input' && (type === 'submit' || type === 'image'))) {
        let form = n.parentNode;
        while (form && form.nodeType === 1 && tag(form) !== 'form') form = form.parentNode;
        if (!form || form.nodeType !== 1) return;
        if (fire(form, 'submit', { bubbles: true, cancelable: true }).defaultPrevented) return;
        throw new Unsupported('navigation is not supported: the click submits a form');
      }
      if (t === 'button' || t === 'input') return;
    }
  };
  const run = async (a) => {
    switch (a.type) {
      case 'click': click(need(a.selector)); return;
      case 'fill': case 'type': {
        const el = need(a.selector);
        const old = typeof el.value === 'string' ? el.value : (attr(el, 'value') ?? '');
        el.value = a.type === 'type' ? old + a.text : a.text;
        changed(el);
        return;
      }
      case 'select': {
        const el = need(a.selector);
        const options = el.querySelectorAll('option');
        let hit = false;
        for (let i = 0; i < options.length && !hit; i++) {
          hit = (attr(options[i], 'value') ?? options[i].textContent) === a.value;
        }
        if (!hit) throw 'no option with value ' + a.value;
        el.value = a.value;
        changed(el);
        return;
      }
      case 'scroll': if (a.selector !== undefined) need(a.selector).scrollIntoView(); else scrollTo(0, a.y); return;
      case 'wait': await delay(a.ms); return;
      case 'waitFor': {
        const limit = a.timeout ?? WAIT_FOR_DEFAULT_MS;
        const end = Date.now() + limit;
        while (!find(a.selector)) {
          const left = end - Date.now();
          if (left <= 0) throw 'no element matched ' + a.selector + ' within ' + limit + ' ms';
          await delay(Math.min(WAIT_FOR_POLL_MS, left));
        }
        return;
      }
      case 'eval': return await new AsyncFunction(a.script)();
    }
    throw new Unsupported('unsupported action type ' + a.type);
  };
  const end = (kind, message) => {
    state = 3;
    reply = kind + ':' + message.replace(/[\r\n]+/g, ' ') + '\n' + ascii('[' + results.join(',') + ']');
  };
  const fail = (a, e) => {
    const message = describe(e);
    results.push(JSON.stringify({ type: a.type, ok: false, error: message }));
    end(e instanceof Unsupported ? 'unsupported' : 'fail', message);
  };
  return () => {
    if (state === 1) return undefined;
    if (state === 2) { state = 0; return 'step'; }
    if (state === 3) return reply;
    if (next >= actions.length) { end('done', ''); return reply; }
    const a = actions[next++];
    state = 1;
    run(a).then((value) => {
      let entry;
      try {
        entry = JSON.stringify(a.type === 'eval'
          ? { type: a.type, ok: true, value: value === undefined ? null : value }
          : { type: a.type, ok: true });
      } catch (e) {
        fail(a, 'the result is not JSON-serializable: ' + describe(e));
        return;
      }
      results.push(entry);
      state = 2;
    }, (e) => fail(a, e));
    return 'run';
  };
})()`

// crawl_actions_begin evaluates the wrapped actions; the control function stays
// with the page for lava.page_call_eval_value, until the custom script's eval replaces it.
// Returns false when the job ended: the page was killed, or the wrapper failed to
// evaluate.
@(private)
crawl_actions_begin :: proc(job: ^Crawl_Job, page: ^lava.Page) -> bool {
	literal, err := json.marshal(job.actions, allocator = context.temp_allocator)

	if err != nil {
		crawl_end(job, .Action_Failed, "the actions could not be encoded")
		return false
	}

	// The two constants are spliced in rather than written into the JS, so the default
	// and the poll the contract comment above names are the ones that run.
	source := strings.concatenate(
		{
			CRAWL_ACTIONS_HEAD,
			string(literal),
			fmt.tprintf(
				");\n  const WAIT_FOR_DEFAULT_MS = %d, WAIT_FOR_POLL_MS = %d;",
				CRAWL_WAIT_FOR_DEFAULT_MS,
				CRAWL_WAIT_FOR_POLL_MS,
			),
			CRAWL_ACTIONS_TAIL,
		},
		context.temp_allocator,
	)
	_, ok := lava.page_eval(page, source, job.url)

	if lava.page_is_finished(page) {
		return false
	}

	if !ok {
		crawl_end(job, .Action_Failed, "the actions wrapper failed to evaluate")
		return false
	}

	return true
}

// crawl_actions_step calls the control function once. For Done, Failed and Unsupported,
// `results` (job.allocator) is the results JSON and `message` (job.allocator) the failed
// action's error.
@(private)
crawl_actions_step :: proc(job: ^Crawl_Job, page: ^lava.Page) -> (reply: Actions_Reply, results: string, message: string) {
	raw, threw := lava.page_call_eval_value(page, job.allocator)

	if threw {
		delete(raw, job.allocator)
		return .Failed, "", strings.clone("the actions' control function threw", job.allocator)
	}

	defer delete(raw, job.allocator)

	switch raw {
	case "":
		return .Pending, "", ""
	case "run":
		return .Started, "", ""
	case "step":
		return .Step, "", ""
	}

	kind, _, rest := strings.partition(raw, ":")
	text, _, json_text := strings.partition(rest, "\n")
	results = strings.clone(json_text, job.allocator)
	message = strings.clone(text, job.allocator)

	switch kind {
	case "done":
		reply = .Done
	case "unsupported":
		reply = .Unsupported
	case:
		reply = .Failed
	}

	return
}
