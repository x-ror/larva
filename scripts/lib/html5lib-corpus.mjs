// The html5lib corpus of the DOM oracle (tests/dom/html5lib), shared by its generator
// (scripts/gen-html5lib-cases.mjs) and its recorder (scripts/record-dom.mjs): how the
// cases are derived from the vendored html5lib-tests .dat inputs, and how Chrome's
// recordings and Lava's pinned gaps are kept, one JSON line per case or view.
//
// This is the only reader of the .dat files. A recording carries what Chrome was fed —
// the input and, for a fragment, the context element — beside what Chrome printed, so
// pkg/html/html5lib_corpus_test.odin parses exactly those bytes and never derives a
// case itself. scripts/gen-html5lib-cases.test.mjs holds chrome.jsonl to the .dat:
// every case generate() derives has a record with its name, input and context, and no
// record has no case.
//
// chrome.jsonl: a header line {chrome, date, runs}, then one record per case, sorted by
// name: {name, [chrome, date, runs], [context], input, tree, serialize}. A record carries
// chrome/date/runs only where they differ from the header, and `context` (html5lib's
// notation, `td` or `svg desc`) only for a fragment. `input` is the input as a JSON
// string, which holds every input the corpus has losslessly: the .dat files are UTF-8
// and inputProblem refuses anything else, so the bytes are the string's UTF-8 (a NUL is
// \u0000, a CR \r); recordInput refuses an input for which that would not hold.
// lava-pins.jsonl: {name, view, exit, stdout} per pinned view, sorted by
// `<name>.<view>`. Both are rewritten only by the functions below (writeAtomic), so key
// order and line order are the same whoever wrote them.

import { readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { GENERATED_PREFIX, VIEWS, inputProblem } from './dom-oracle.mjs';
import { ROOT } from './web-oracle.mjs';

export const DAT_DIR = join(ROOT, 'tests/dom/html5lib');
export const CORPUS_JSONL = join(DAT_DIR, 'chrome.jsonl');
export const PINS_JSONL = join(DAT_DIR, 'lava-pins.jsonl');
// The prefix every corpus case name starts with (scripts/lib/dom-oracle.mjs).
export const CASE_PREFIX = GENERATED_PREFIX;

// What a recording carries besides its views; a record overrides the header with any.
const META = ['chrome', 'date', 'runs'];
// What Chrome was fed, in the record's key order: the context only for a fragment.
const FED = ['context', 'input'];

// The section lines of a test (tree-construction/README.md); anything else is content.
const SECTIONS = new Set([
  '#data',
  '#errors',
  '#new-errors',
  '#document-fragment',
  '#script-off',
  '#script-on',
  '#document',
]);

/**
 * Reads one .dat file into its tests: `{data, fragment, script, document}`, where
 * `fragment` is the #document-fragment context or null, `script` 'on', 'off' or null,
 * and `document` the expected dump with its lines' newlines. A test starts at a
 * `#data` line at the top of the file or after a blank line; a blank line anywhere
 * else is content (a text node or an input may hold one). Throws on a test missing
 * #errors or #document, rather than reading a broken file as fewer tests.
 */
export function parseDat(text) {
  const lines = text.split('\n');
  const tests = [];
  let cur = null;
  let section = null;
  const close = () => {
    if (!cur) return;
    if (!cur.seen.has('#errors')) throw new Error(`test ${tests.length + 1}: no #errors`);
    if (!cur.seen.has('#document')) throw new Error(`test ${tests.length + 1}: no #document`);
    // The data loses only its final newline (the line break before #errors). The
    // document's last line is followed by the blank separator line, which is not
    // part of it.
    let doc = cur.document;
    while (doc.length && doc[doc.length - 1] === '') doc = doc.slice(0, -1);
    tests.push({
      data: cur.data.join('\n'),
      fragment: cur.fragment,
      script: cur.script,
      document: doc.map((l) => l + '\n').join(''),
    });
    cur = null;
  };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (line === '#data' && (i === 0 || lines[i - 1] === '')) {
      close();
      cur = { data: [], document: [], fragment: null, script: null, seen: new Set(['#data']) };
      section = '#data';
      continue;
    }
    if (!cur) {
      if (line === '') continue;
      throw new Error(`line ${i + 1}: content before the first #data`);
    }
    // In the data, only #errors ends it: an input line may look like any section.
    if (section === '#data' ? line === '#errors' : SECTIONS.has(line) && section !== '#document') {
      section = line;
      cur.seen.add(line);
      if (line === '#script-on') cur.script = 'on';
      if (line === '#script-off') cur.script = 'off';
      continue;
    }
    if (section === '#data') cur.data.push(line);
    else if (section === '#document-fragment' && cur.fragment === null) cur.fragment = line;
    else if (section === '#document') cur.document.push(line);
  }
  close();
  return tests;
}

/**
 * The case name of the `index`th (0-based) test of `file`. A context in html5lib's
 * notation (`svg desc`) becomes `frag-svg-desc`; fragmentContext in
 * scripts/lib/dom-oracle.mjs reads it back.
 */
export function caseName(file, index, fragment) {
  const stem = file.replace(/\.dat$/, '').toLowerCase();
  const base = `${CASE_PREFIX}${stem}-${String(index + 1).padStart(3, '0')}`;
  return fragment === null ? base : `${base}.frag-${fragment.replace(' ', '-')}`;
}

/**
 * The vendored .dat files, name → text, in name order. Throws on a file that is not
 * UTF-8: read as a string it would be repaired silently, and every input derived from
 * it would differ from the file's bytes.
 */
export function readDats(dir = DAT_DIR) {
  const strict = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
  return new Map(
    readdirSync(dir)
      .filter((f) => f.endsWith('.dat'))
      .sort()
      .map((f) => {
        try {
          return [f, strict.decode(readFileSync(join(dir, f)))];
        } catch {
          throw new Error(`${f} is not UTF-8`);
        }
      }),
  );
}

/**
 * Every case the .dat files make, name → input bytes, its fragment context (name →
 * html5lib's notation, null for a document), and every test left out with its reason.
 */
export function generate(dats = readDats()) {
  const cases = new Map();
  const contexts = new Map();
  const skipped = [];
  const tests = [];
  for (const [file, text] of dats) {
    parseDat(text).forEach((t, i) => {
      const name = caseName(file, i, t.fragment);
      const bytes = Buffer.from(t.data, 'utf8');
      tests.push({ name, ...t });
      if (t.script === 'on') {
        skipped.push({ name, reason: 'needs scripting on; a DOMParser document has it off' });
        return;
      }
      const problem = inputProblem(bytes);
      if (problem) {
        skipped.push({ name, reason: `the input ${problem}` });
        return;
      }
      if (cases.has(name)) throw new Error(`${file}: two tests name ${name}`);
      cases.set(name, bytes);
      contexts.set(name, t.fragment);
    });
  }
  return { cases, contexts, skipped, tests };
}

// A JSONL text's lines; its final newline ends the last one.
function jsonLines(text) {
  const lines = text.split('\n');
  if (lines[lines.length - 1] === '') lines.pop();
  return lines;
}

/**
 * Splits a chrome.jsonl text into its header and its records, name → record, each
 * record with the header's metadata filled in where it carries none of its own. Throws
 * on a line that is not a recording.
 */
export function parseCorpus(text) {
  const [first, ...rest] = jsonLines(text);
  const header = first === undefined ? null : JSON.parse(first);
  if (header === null || typeof header.chrome !== 'string') {
    throw new Error('chrome.jsonl:1: not a header naming the Chrome build');
  }
  const records = new Map();
  rest.forEach((line, i) => {
    const r = JSON.parse(line);
    if (
      typeof r.name !== 'string' ||
      typeof r.input !== 'string' ||
      (r.context !== undefined && typeof r.context !== 'string') ||
      VIEWS.some((v) => typeof r[v] !== 'string')
    ) {
      throw new Error(`chrome.jsonl:${i + 2}: not a {name, input, tree, serialize} recording`);
    }
    if (records.has(r.name)) throw new Error(`chrome.jsonl:${i + 2}: ${r.name} recorded twice`);
    records.set(r.name, {
      ...Object.fromEntries(META.map((k) => [k, header[k]])),
      context: null,
      ...r,
    });
  });
  return { header, records };
}

/** The recordings of the committed chrome.jsonl (parseCorpus's records). */
export function readRecordings(text = readFileSync(CORPUS_JSONL, 'utf8')) {
  return parseCorpus(text).records;
}

/**
 * The chrome.jsonl text for `records` (full records, metadata included). The header
 * is the metadata most records share — ties go to the smallest serialized form — and a
 * record states only the fields in which it differs, so re-recording the whole corpus
 * with one build writes no override at all. Lines are sorted by name, keys in one
 * order, so equal recordings always write equal bytes.
 */
export function formatCorpus(records) {
  const tally = new Map();
  for (const r of records.values()) {
    const key = JSON.stringify(Object.fromEntries(META.map((k) => [k, r[k]])));
    tally.set(key, (tally.get(key) ?? 0) + 1);
  }
  const [headerText] = [...tally].sort((a, b) => b[1] - a[1] || (a[0] < b[0] ? -1 : 1))[0] ?? [];
  if (headerText === undefined) throw new Error('no recordings to write');
  const header = JSON.parse(headerText);
  const lines = [headerText];
  for (const name of [...records.keys()].sort()) {
    const r = records.get(name);
    const line = { name };
    for (const k of META) if (r[k] !== header[k]) line[k] = r[k];
    if (r.context !== null && r.context !== undefined) line.context = r.context;
    line.input = r.input;
    for (const v of VIEWS) line[v] = r[v];
    lines.push(JSON.stringify(line));
  }
  return lines.join('\n') + '\n';
}

/**
 * chrome.jsonl's text with `fresh` (name → full record) recorded into it. A fresh
 * recording whose input, context, views and Chrome build equal the stored ones confirms
 * that record and keeps it, date and all: the date says when those bytes were recorded with that
 * build, and a reproduced recording changes nothing. Any other is replaced whole.
 */
export function mergeRecordings(text, fresh) {
  const { records } = parseCorpus(text);
  for (const [name, r] of fresh) {
    const old = records.get(name);
    const same =
      old &&
      old.chrome === r.chrome &&
      [...FED, ...VIEWS].every((k) => (old[k] ?? null) === (r[k] ?? null));
    if (!same) records.set(name, r);
  }
  return formatCorpus(records);
}

/** Parses lava-pins.jsonl into `<case>.<view>` → {name, view, exit, stdout}. */
export function parsePins(text) {
  const pins = new Map();
  jsonLines(text).forEach((line, i) => {
    const p = JSON.parse(line);
    if (typeof p.name !== 'string' || !VIEWS.includes(p.view) || typeof p.stdout !== 'string') {
      throw new Error(`lava-pins.jsonl:${i + 1}: not a {name, view, exit, stdout} pin`);
    }
    pins.set(`${p.name}.${p.view}`, p);
  });
  return pins;
}

/** The lava-pins.jsonl text for `pins` (parsePins's shape), sorted by unit. */
export function formatPins(pins) {
  return [...pins.keys()]
    .sort()
    .map((unit) => {
      const p = pins.get(unit);
      return JSON.stringify({ name: p.name, view: p.view, exit: p.exit, stdout: p.stdout }) + '\n';
    })
    .join('');
}

/**
 * An input's bytes as the record's `input` string. Throws when the bytes are not the
 * string's UTF-8 — a lone surrogate or an invalid sequence would be replaced on the way
 * into JSON, and the record would no longer hold what Chrome was fed.
 */
export function recordInput(bytes) {
  const text = Buffer.from(bytes).toString('utf8');
  if (!Buffer.from(text, 'utf8').equals(Buffer.from(bytes))) {
    throw new Error('the input is not UTF-8 a JSON string can carry unchanged');
  }
  return text;
}

/**
 * Replaces `file` with `text` whole or not at all: written to a temporary file beside it,
 * then renamed over it, so a write cut short (a full disk, a killed recorder) leaves the
 * old recording, never half a new one. `write` is the write step, for the test.
 */
export function writeAtomic(file, text, write = writeFileSync) {
  const tmp = join(dirname(file), `.${basename(file)}.${process.pid}.tmp`);
  try {
    write(tmp, text);
    renameSync(tmp, file);
  } finally {
    rmSync(tmp, { force: true });
  }
}
