#!/usr/bin/env node
// The html5lib part of the DOM oracle (tests/dom, stage 3b of docs/LARVA.md), derived
// from the vendored html5lib-tests tree-construction inputs in tests/dom/html5lib/.
//
//   node scripts/gen-html5lib-cases.mjs                 # list the cases and what is left out
//   node scripts/gen-html5lib-cases.mjs --check         # chrome.jsonl's names, inputs, contexts vs the .dat
//   node scripts/gen-html5lib-cases.mjs --cross-check   # Chrome's trees vs html5lib's own
//
// Each test becomes one case, `html5lib-<file>-<NNN>` — its #data, byte for byte, is the
// input — or `html5lib-<file>-<NNN>.frag-<context>` when it has a #document-fragment
// context (`svg desc` names as `frag-svg-desc`). NNN is the test's 1-based place in its
// file, so a left-out test does not renumber the rest. Nothing is written as a file:
// each case is one line of tests/dom/html5lib/chrome.jsonl holding the input Chrome was
// fed, its fragment context and Chrome's two views, and pkg/html's
// html5lib_corpus_matches_chrome judges those records in-process without reading a .dat.
// --check is what holds the records to the .dat. html5lib's expected trees are NOT the expectation (CLAUDE.md §6;
// docs/LARVA.md decision 1). They serve only --cross-check, which reports where Chrome
// and html5lib disagree, for whoever reads a failing case.
//
// Left out, with the reason printed on every run:
//   - #script-on tests: Chrome records through DOMParser, whose documents have
//     scripting disabled, so it cannot produce a scripting-on parse. Stage 4 pages
//     parse with scripting on; their oracle is a navigation, not this suite.
//   - inputs the recorder refuses (inputProblem in scripts/lib/dom-oracle.mjs).
//   - tree-construction/scripted/ was not vendored: those tests run script.
// scripts/gen-html5lib-cases.test.mjs runs --check's comparison, so a .dat update whose
// cases nobody recorded, or a recording no .dat test generates, fails there.
//
//   node scripts/gen-html5lib-cases.mjs --update-known NAME...   # re-pin corpus gaps
//
// re-pins the listed views (tests/dom/known-gaps.txt) of the named cases in
// tests/dom/html5lib/lava-pins.jsonl from what bin/lava (LAVA_BIN) prints for them, as
// the DOM runner's --update-known does for a hand case. The derivation, the recordings'
// and the pins' formats live in scripts/lib/html5lib-corpus.mjs, shared with
// scripts/record-dom.mjs, which records the corpus into chrome.jsonl.

import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { KNOWN_FILE, STAGES, VIEWS, fragmentContext, lavaArgs } from './lib/dom-oracle.mjs';
import {
  PINS_JSONL,
  formatPins,
  generate,
  parsePins,
  readRecordings,
  writeAtomic,
} from './lib/html5lib-corpus.mjs';
import { ROOT, parseKnown } from './lib/web-oracle.mjs';

/**
 * How chrome.jsonl differs from what the vendored .dat files generate (`cases` and
 * `contexts` are generate()'s): a case nobody recorded, a recording no vendored test
 * generates, and a record whose input or fragment context is not its test's. The corpus
 * test parses each record's own input in its own context, so this check is the only
 * thing that ties what it judges to the .dat.
 */
export function driftProblems(cases, recorded, contexts) {
  const problems = [];
  for (const [name, bytes] of cases) {
    const r = recorded.get(name);
    if (!r) problems.push(`${name} has no recording in chrome.jsonl`);
    else if (!Buffer.from(r.input, 'utf8').equals(bytes))
      problems.push(`${name}: chrome.jsonl's input is not the .dat's`);
    else if ((r.context ?? null) !== contexts.get(name))
      problems.push(`${name}: chrome.jsonl's context is not the .dat's`);
  }
  for (const name of [...recorded.keys()].sort()) {
    if (!cases.has(name))
      problems.push(`chrome.jsonl records ${name}, which no vendored test generates`);
  }
  return problems;
}

/**
 * html5lib's dump sorts each element's attributes by name; ours keeps them in
 * element order (dumpTree's one departure). Sorts every run of attribute lines so
 * the two can be compared. An item is a `| ` line with the lines up to the next one
 * (a text node or a value may span lines); an attribute item is one whose content
 * after the indent is not an element, a text, a comment, a doctype or `content`.
 */
export function sortAttributes(dump) {
  // Every line ends in '\n'; split on the content only, so the last item does not
  // carry the final newline into a sort.
  const trailing = dump.endsWith('\n');
  const items = [];
  for (const line of (trailing ? dump.slice(0, -1) : dump).split('\n')) {
    if (line.startsWith('| ') || items.length === 0) items.push(line);
    else items[items.length - 1] += '\n' + line;
  }
  const isAttr = (item) => {
    const body = item.slice(2).trimStart();
    return (
      !(body.startsWith('<') || body.startsWith('"') || body === 'content') && body.includes('="')
    );
  };
  const indent = (item) => item.length - item.slice(2).trimStart().length;
  const key = (item) => item.slice(2).trimStart().split('="')[0];
  const out = [];
  for (let i = 0; i < items.length;) {
    if (!isAttr(items[i])) {
      out.push(items[i++]);
      continue;
    }
    const run = [];
    const depth = indent(items[i]);
    while (i < items.length && isAttr(items[i]) && indent(items[i]) === depth) run.push(items[i++]);
    run.sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0));
    out.push(...run);
  }
  return out.join('\n') + (trailing ? '\n' : '');
}

/**
 * Compares Chrome's recorded tree (`recorded(name)`, null when there is none) with
 * html5lib's expected one, attributes sorted on both sides. Fragment tests compare
 * the same way: html5lib dumps the context element's children, as our view does.
 */
export function crossCheck(tests, recorded) {
  const result = { agree: [], differ: [], unrecorded: [] };
  for (const t of tests) {
    const tree = recorded(t.name);
    if (tree === null) result.unrecorded.push(t.name);
    else if (sortAttributes(tree) === sortAttributes(t.document)) result.agree.push(t.name);
    else result.differ.push(t.name);
  }
  return result;
}

function main(args) {
  const { cases, contexts, skipped, tests } = generate();
  if (args[0] === '--check') {
    const problems = driftProblems(cases, readRecordings(), contexts);
    for (const p of problems) console.error(`drift: ${p}`);
    console.log(`html5lib: ${cases.size} cases, ${problems.length} drifted`);
    return problems.length ? 1 : 0;
  }
  if (args[0] === '--cross-check') {
    const recorded = readRecordings();
    const r = crossCheck(
      tests.filter((t) => cases.has(t.name)),
      (name) => recorded.get(name)?.tree ?? null,
    );
    for (const n of r.differ) console.log(`differ ${n}`);
    console.log(
      `html5lib vs Chrome trees: ${r.agree.length} agree, ${r.differ.length} differ, ${r.unrecorded.length} unrecorded`,
    );
    return 0;
  }
  if (args[0] === '--update-known') return updateKnown(args.slice(1), cases);
  if (args.length) {
    console.error(`gen-html5lib-cases: unknown argument ${args[0]}`);
    return 2;
  }
  for (const s of skipped) console.log(`left out ${s.name}: ${s.reason}`);
  console.log(`html5lib: ${cases.size} cases, ${skipped.length} left out`);
  return 0;
}

// Re-pins every listed view of the named cases. Lava is run as the DOM runner ran it on a
// case file: `lava html [--tree] [--fragment CTX] <file>`, the input in a temporary file.
function updateKnown(names, cases) {
  if (names.length === 0) {
    console.error('gen-html5lib-cases: --update-known wants the case names to re-pin');
    return 2;
  }
  const known = parseKnown(readFileSync(KNOWN_FILE, 'utf8'), STAGES);
  const pins = parsePins(readFileSync(PINS_JSONL, 'utf8'));
  const lava = process.env.LAVA_BIN || join(ROOT, 'bin/lava');
  const dir = mkdtempSync(join(tmpdir(), 'larva-html5lib-pin-'));
  try {
    for (const name of names) {
      if (!cases.has(name)) {
        console.error(`gen-html5lib-cases: no corpus case ${name}`);
        return 2;
      }
      const views = VIEWS.filter((v) => known.has(`${name}.${v}`));
      if (views.length === 0) {
        console.error(
          `gen-html5lib-cases: ${name} has no view in known-gaps.txt; only a listed gap is pinned`,
        );
        return 2;
      }
      const file = join(dir, 'input.html');
      writeFileSync(file, cases.get(name));
      for (const view of views) {
        const r = spawnSync(lava, lavaArgs(view, fragmentContext(name), file), {
          encoding: 'utf8',
        });
        if (r.status === null) {
          console.error(`gen-html5lib-cases: ${name}.${view} did not finish`);
          return 1;
        }
        pins.set(`${name}.${view}`, { name, view, exit: r.status, stdout: r.stdout });
        console.log(`pinned ${name}.${view} (exit ${r.status})`);
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  writeAtomic(PINS_JSONL, formatPins(pins));
  return 0;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  process.exit(main(process.argv.slice(2)));
}
