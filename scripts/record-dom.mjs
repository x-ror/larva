#!/usr/bin/env node
// Records the DOM oracle: parses each tests/dom case in headless Chrome and writes
// tests/dom/cases/<case>.expected — the tree dump and the serialization
// (scripts/lib/dom-oracle.mjs defines both) under the Window suite's header
// (scripts/lib/web-oracle.mjs formatExpected).
//
// An html5lib corpus case (`html5lib-*`) has no file: its input is derived from the
// vendored .dat (scripts/lib/html5lib-corpus.mjs generate), and its record — that input,
// its fragment context and Chrome's two views — goes into tests/dom/html5lib/chrome.jsonl,
// which is rewritten once at the end, atomically (mergeRecordings, writeAtomic): sorted,
// one key order, header first. A re-recording whose input, context, views and Chrome
// build equal the stored ones keeps its record, date included, so re-recording an
// unchanged corpus leaves the file byte for byte as it was.
//
//   node scripts/record-dom.mjs                      # every case
//   node scripts/record-dom.mjs void-elements ...    # only these
//   node scripts/record-dom.mjs --jobs 8 html5lib-   # every corpus case, 8 at once
//   node scripts/record-dom.mjs --runs 5 --chrome /path/to/chrome
//
// Each case runs --runs times (default 3), each in a fresh Chrome profile, and is
// written only if every run produced the same bytes and the harness threw in none:
// the Window suite's rule (web-oracle.mjs recordVerdict). No virtual time: the
// harness page does all its work in one inline script, before the load event that
// --dump-dom waits for.
//
// --jobs records that many cases side by side (default 1). Each run is still its own
// Chrome in its own profile, so cases share nothing but the server; the html5lib
// corpus (~1800 cases) takes minutes with it instead of a quarter of an hour. A name
// ending in '-' selects every case it prefixes.
//
// A navigation case (`<topic>.nav[-<label>].html`, stage 3c) is recorded through a
// page load instead of DOMParser: its bytes are served with its Content-Type into a
// frame of the harness (dom-oracle.mjs navPage), so Chrome sniffs and decodes them.
//
// A scripted page case (`<topic>.page.html`, stage 4a) loads the same way, as UTF-8 and
// with scripting on (dom-oracle.mjs scriptedPage): its views are of the document after
// its scripts ran. Its external scripts are sibling `.js` files, served from /raw/ beside
// it (dom-oracle.mjs pageScript), as `lava page` reads them from beside the case.

import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  CASES_DIR,
  domPage,
  fragmentContext,
  inputProblem,
  isPageCase,
  listCases,
  NAV_PAGE_TYPE,
  navCharset,
  navContentType,
  navPage,
  PAGE_CONTENT_TYPE,
  PAGE_CSP,
  PAGE_SCRIPT_TYPE,
  pageScript,
  scriptedPage,
  splitViews,
} from './lib/dom-oracle.mjs';
import {
  CASE_PREFIX,
  CORPUS_JSONL,
  generate,
  mergeRecordings,
  recordInput,
  writeAtomic,
} from './lib/html5lib-corpus.mjs';
import {
  chromeVersion as readChromeVersion,
  formatExpected,
  recordRuns,
  startServer,
} from './lib/web-oracle.mjs';

const args = process.argv.slice(2);
let chrome = process.env.CHROME_BIN || 'google-chrome';
let runs = 3;
let jobs = 1;
const names = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--chrome') chrome = args[++i];
  else if (args[i] === '--runs') runs = Number(args[++i]);
  else if (args[i] === '--jobs') jobs = Number(args[++i]);
  else if (args[i].startsWith('-')) die(`unknown option ${args[i]}`);
  else names.push(args[i]);
}
if (!Number.isInteger(runs) || runs < 1) die('--runs wants a positive integer');
if (!Number.isInteger(jobs) || jobs < 1) die('--jobs wants a positive integer');

// Hand cases are files; corpus cases are derived from the .dat, input bytes by name.
const corpus = generate().cases;
const all = [
  ...listCases().filter((c) => !c.startsWith(CASE_PREFIX)),
  ...[...corpus.keys()].sort(),
];
const selected = [];
for (const n of names) {
  const hit = n.endsWith('-') ? all.filter((c) => c.startsWith(n)) : all.filter((c) => c === n);
  if (hit.length === 0) die(`no such case: ${n}${n.endsWith('-') ? '*' : ''}`);
  selected.push(...hit);
}
if (names.length === 0) selected.push(...all);

let chromeVersion;
try {
  chromeVersion = readChromeVersion(chrome);
} catch (e) {
  die(e.message);
}

const inputs = new Map();
// A navigation case (navCharset) is a frame in its harness, served its bytes from
// /raw/; every other case travels inside its harness page.
const pageFor = (name) => {
  const input = inputs.get(name);
  if (input === undefined) return null;
  if (isPageCase(name)) return scriptedPage(name);
  if (navCharset(name) !== null) return { type: NAV_PAGE_TYPE, body: navPage(name) };
  return domPage(name, input, fragmentContext(name));
};
const rawFor = (name) => {
  // A page case's external script: a sibling `.js` file, whichever case asks for it.
  if (name.endsWith('.js')) {
    const script = pageScript(name);
    return script === null ? null : { type: PAGE_SCRIPT_TYPE, body: script };
  }
  const input = inputs.get(name);
  if (input !== undefined && isPageCase(name)) {
    return { type: PAGE_CONTENT_TYPE, body: input, csp: PAGE_CSP };
  }
  const charset = navCharset(name);
  return input === undefined || charset === null
    ? null
    : { type: navContentType(charset), body: input };
};

const server = await startServer(CASES_DIR, { pageFor, rawFor });
const date = new Date().toISOString().slice(0, 10);
let failed = 0;
// The corpus cases recorded this run, written into chrome.jsonl once they all ran.
const fresh = new Map();

const recordOne = async (name) => {
  const input = corpus.get(name) ?? readFileSync(join(CASES_DIR, `${name}.html`));
  // A navigation case's bytes are the charset sniffing under test: any encoding goes.
  const problem = navCharset(name) === null ? inputProblem(input) : null;
  if (problem) {
    failed++;
    console.error(`FAIL ${name}: the input ${problem}`);
    return;
  }
  inputs.set(name, input);
  const res = await recordRuns(chrome, `${server.origin}/page/${name}`, runs);
  if (!res.error) {
    try {
      splitViews(res.output);
    } catch (e) {
      res.error = `the views cannot be told apart: ${e.message}`;
    }
  }
  if (res.error) {
    failed++;
    console.error(`FAIL ${name}: ${res.error}`);
    return;
  }
  if (corpus.has(name)) {
    const views = splitViews(res.output);
    // What Chrome was fed goes into the record beside what it printed: the corpus test
    // parses exactly these bytes in exactly this context.
    const context = fragmentContext(name);
    fresh.set(name, {
      name,
      chrome: chromeVersion,
      date,
      runs,
      context,
      input: recordInput(input),
      ...views,
    });
    console.log(`recorded ${name} (${res.output.split('\n').length - 1} lines)`);
    return;
  }
  const meta = {
    chrome: chromeVersion,
    date,
    runs,
    command: `node scripts/record-dom.mjs ${runs === 3 ? '' : `--runs ${runs} `}${name}`,
  };
  writeFileSync(join(CASES_DIR, `${name}.expected`), formatExpected(meta, res.output));
  console.log(`recorded ${name} (${res.output.split('\n').length - 1} lines)`);
};

try {
  let next = 0;
  const worker = async () => {
    while (next < selected.length) await recordOne(selected[next++]);
  };
  await Promise.all(Array.from({ length: Math.min(jobs, selected.length) }, worker));
} finally {
  await server.close();
}
if (fresh.size > 0) {
  writeAtomic(CORPUS_JSONL, mergeRecordings(readFileSync(CORPUS_JSONL, 'utf8'), fresh));
  console.log(`chrome.jsonl: ${fresh.size} corpus case(s) recorded into it`);
}
console.log(`${chromeVersion}: ${selected.length - failed} recorded, ${failed} failed`);
process.exit(failed ? 1 : 0);

function die(msg) {
  console.error(`record-dom: ${msg}`);
  process.exit(2);
}
