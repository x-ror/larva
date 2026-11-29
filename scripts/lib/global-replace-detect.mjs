// Detector for the spin-forever class: a GLOBAL-flag regex reaching a method that
// loops on RegExpExec.
//
// Why this is a script and not a sentence. `RegExp.prototype[Symbol.replace]` in global
// mode only advances `lastIndex` on an EMPTY match, so under a forged
// `RegExp.prototype.exec` it never returns. The tree-wide claim "no such site remains"
// was written into ROADMAP.md by hand five times and was wrong five times, because the
// ad-hoc pass behind it kept being narrower than the prose describing it:
//
//   pass 1  matched a regex LITERAL written at the call site       -> missed 3 sites
//   pass 2  added identifiers bound to a literal                   -> missed 1 site
//   pass 3  (this file) adds `new RegExp(pattern, 'g')` bindings
//
// So the recipe lives here, is exercised by its own fixtures in
// scripts/lib/global-replace-fixtures.mjs, and runs in `make check-js`. A detector that
// has gone blind must fail loudly rather than print a reassuring zero — the fixtures are
// checked before the tree is, exactly as the primordials ratchet does.
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, dirname, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as acorn from 'acorn';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const JS_DIR = join(ROOT, 'pkg', 'runtime', 'js');

// The methods whose spec algorithm loops on RegExpExec when the pattern is global.
// `search` and a non-global `match` do a single exec and cannot spin, but they are
// included for `replace`/`replaceAll`/`matchAll`/`split`/`match` parity of reporting —
// a global regex reaching any of them is worth seeing.
const LOOPING = new Set(['replace', 'replaceAll', 'match', 'matchAll', 'split', 'search']);
const PRIMORDIAL_RE = /^StringPrototype(Replace|ReplaceAll|Match|MatchAll|Split|Search)$/;

// Sites that are known, declared, and deliberately still open. Each needs a reason and
// a tracking issue; the point of listing them here rather than deleting the
// check is that the count is enforced — a NEW site cannot hide behind an old one.
//
// Keys are stable: `file:bindingName` (or `file:how:what` for literals). Keying by
// line number (#337) broke the gate on every edit above the site and taught reviewers
// to ignore a hang alarm — three moves in one PR (#330: 572→607→609→660).
// Empty since S5b deleted internal/util/inspect.js, the one allowed site's file.
const ALLOWED = new Map([]);

// Stable allowlist identity for a hit. Prefer the binding name when the pattern is
// `name = …`; fall back to how+what so literal sites stay uniquely addressable.
export function allowKey(hit) {
  const m = typeof hit.what === 'string' ? hit.what.match(/^([A-Za-z_$][\w$]*)\s*=/) : null;
  if (m) return `${hit.file}:${m[1]}`;
  return `${hit.file}:${hit.how}:${hit.what}`;
}

function walk(dir, out = []) {
  for (const entry of readdirSync(dir)) {
    const p = join(dir, entry);
    if (statSync(p).isDirectory()) walk(p, out);
    else if (p.endsWith('.js')) out.push(p);
  }
  return out;
}

// Collect identifiers bound to a global-flag regex — both `/x/g` and
// `new RegExp(p, 'g')`. Module scope only; that is where every real instance lives, and
// a wider analysis would need real scope tracking for no observed benefit.
function globalRegexBindings(ast) {
  const found = new Map();
  (function visit(node) {
    if (!node || typeof node !== 'object') return;
    if (node.type === 'VariableDeclarator' && node.id?.type === 'Identifier') {
      const init = node.init;
      if (init?.type === 'Literal' && init.regex?.flags.includes('g')) {
        found.set(node.id.name, `/${init.regex.pattern}/${init.regex.flags}`);
      } else if (
        init?.type === 'NewExpression' &&
        init.callee?.type === 'Identifier' &&
        init.callee.name === 'RegExp'
      ) {
        // The flags argument is arg 1. A non-literal flags expression is reported as
        // unknown rather than assumed safe — failing loud beats a silent miss.
        const flags = init.arguments?.[1];
        if (!flags) return;
        if (flags.type === 'Literal' && typeof flags.value === 'string') {
          if (flags.value.includes('g')) found.set(node.id.name, `new RegExp(…, '${flags.value}')`);
        } else {
          found.set(node.id.name, 'new RegExp(…, <computed flags>)');
        }
      }
    }
    for (const key of Object.keys(node)) {
      const value = node[key];
      if (Array.isArray(value)) value.forEach(visit);
      else if (value && typeof value.type === 'string') visit(value);
    }
  })(ast);
  return found;
}

export function scanSource(source, label = '<source>') {
  const ast = acorn.parse(source, { ecmaVersion: 2023, locations: true });
  const bindings = globalRegexBindings(ast);
  const hits = [];
  (function visit(node) {
    if (!node || typeof node !== 'object') return;
    if (node.type === 'CallExpression') {
      const args = node.arguments || [];
      let arg = null;
      let how = null;
      if (
        node.callee?.type === 'MemberExpression' &&
        !node.callee.computed &&
        LOOPING.has(node.callee.property?.name)
      ) {
        arg = args[0];
        how = `.${node.callee.property.name}()`;
      } else if (node.callee?.type === 'Identifier' && PRIMORDIAL_RE.test(node.callee.name)) {
        // The primordial wrappers take the receiver first, so the pattern is arg 1.
        arg = args[1];
        how = `${node.callee.name}()`;
      }
      if (arg) {
        if (arg.type === 'Literal' && arg.regex?.flags.includes('g')) {
          hits.push({
            line: node.loc.start.line,
            how,
            what: `/${arg.regex.pattern}/${arg.regex.flags}`,
            via: 'literal',
          });
        } else if (arg.type === 'Identifier' && bindings.has(arg.name)) {
          hits.push({
            line: node.loc.start.line,
            how,
            what: `${arg.name} = ${bindings.get(arg.name)}`,
            via: 'binding',
          });
        }
      }
    }
    for (const key of Object.keys(node)) {
      const value = node[key];
      if (Array.isArray(value)) value.forEach(visit);
      else if (value && typeof value.type === 'string') visit(value);
    }
  })(ast);
  return hits.map((h) => ({ ...h, file: label }));
}

// `jsDir` is the embedded-JS directory to walk; the CLI passes another tree's only for
// its own wiring test (scripts/check-global-replace.test.mjs).
export function scanTree(jsDir = JS_DIR) {
  const hits = [];
  for (const file of walk(jsDir).sort()) {
    const key = relative(jsDir, file).split(sep).join('/');
    for (const hit of scanSource(readFileSync(file, 'utf8'), key)) hits.push(hit);
  }
  return hits;
}

/**
 * The gate's verdict, apart from the CLI so each refusal is pinned in-process
 * (scripts/check-global-replace.test.mjs): a CLI-only decision survived all three
 * mutants that disabled it, because the real tree is clean and nothing ran the CLI on
 * one that is not.
 *
 * @param {{selfTestFailures: string[], scan: () => object[], allowed?: Map<string, string>, list?: boolean}} input
 *   `scan` is called only once the self-test passed: a blind detector must not get to
 *   print a reassuring count, and that holds for `list` (every site, exit 0) too.
 * @returns {{code: 0 | 1, out: string[], err: string[]}}
 */
export function gateReport({ selfTestFailures, scan, allowed = ALLOWED, list = false }) {
  const out = [];
  const err = [];
  // The detector checks itself before it reports on the tree. A blind detector printing a
  // reassuring zero is the exact failure this gate was created to stop, so a fixture
  // mismatch refuses without ever scanning.
  if (selfTestFailures.length > 0) {
    err.push('global-replace detector SELF-TEST FAILED — the detector itself is broken:');
    for (const f of selfTestFailures) err.push(`  ${f}`);
    err.push(
      '\nEvery fixture above pins a shape this detector must see, or a shape it must not\n' +
        'count. Three of them are regressions that shipped a false "closed tree-wide"\n' +
        'claim. Fix the detector before trusting any number it prints.',
    );
    return { code: 1, out, err };
  }

  const hits = scan();
  if (list) {
    for (const h of hits) {
      const key = allowKey(h);
      out.push(
        `${key.padEnd(40)} L${String(h.line).padStart(4)} ${h.how.padEnd(14)} ${h.what}  [${h.via}]${allowed.has(key) ? '  ALLOWED' : ''}`,
      );
    }
    out.push(`\n${hits.length} site(s); ${allowed.size} allowed.`);
    return { code: 0, out, err };
  }
  // Stable keys (file:binding), not file:line — see #337 / allowKey above.
  const unexpected = hits.filter((h) => !allowed.has(allowKey(h)));
  const stale = [...allowed.keys()].filter((key) => !hits.some((h) => allowKey(h) === key));

  if (unexpected.length > 0) {
    err.push('Global-flag regex reaching a RegExpExec loop — this hangs under a forged exec:\n');
    for (const h of unexpected) err.push(`  ${h.file}:${h.line}  ${h.how}  ${h.what}  [${h.via}]`);
    err.push(
      '\nDrop the regex entirely rather than capturing it: the re-read of `R.exec` is INSIDE\n' +
        '`@@replace`, so a captured replace is not a fix. `primordials.replaceCharAll(s,\n' +
        'needle, repl)` covers a single character; anything wider wants a code-unit scan.\n' +
        'If a site genuinely cannot be rewritten, add it to ALLOWED in\n' +
        'scripts/lib/global-replace-detect.mjs with a reason and a tracking issue.',
    );
    return { code: 1, out, err };
  }

  // A stale allowlist entry is a failure, not a skip — the same rule the mutation runner
  // applies. It means the site moved or was fixed, and the reason attached to it is now
  // describing nothing.
  if (stale.length > 0) {
    err.push('ALLOWED lists a site that no longer exists:\n');
    for (const key of stale) err.push(`  ${key}`);
    err.push('\nRemove the entry (and its ROADMAP line) — a stale exemption hides the next one.');
    return { code: 1, out, err };
  }

  out.push(
    `OK: no unallowed global-flag replace (${hits.length} site(s), ${allowed.size} allowed and recorded).`,
  );
  return { code: 0, out, err };
}

export { ALLOWED, JS_DIR };
