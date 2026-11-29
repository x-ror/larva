// Tests for the html5lib corpus generator (scripts/gen-html5lib-cases.mjs) and the
// library it shares with the recorder (scripts/lib/html5lib-corpus.mjs): the .dat
// reader, the JSONL writers, the case names it gives, what it leaves out and why, the drift check that
// keeps tests/dom/html5lib/chrome.jsonl in step with the vendored inputs, and the
// cross-check's normalisation of html5lib's sorted attributes. A gate script: the drift
// check is what stops a .dat update nobody recorded — or a recording no test generates —
// from passing as if it were the corpus.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { crossCheck, driftProblems, sortAttributes } from './gen-html5lib-cases.mjs';
import {
  CASE_PREFIX,
  DAT_DIR,
  caseName,
  formatCorpus,
  formatPins,
  generate,
  mergeRecordings,
  parseCorpus,
  parseDat,
  parsePins,
  readDats,
  readRecordings,
  recordInput,
  writeAtomic,
} from './lib/html5lib-corpus.mjs';
import { fragmentContext } from './lib/dom-oracle.mjs';
import { caseFloor } from './lib/web-oracle.mjs';

const DAT = [
  '#data',
  '<p>One<p>Two',
  '#errors',
  '(1,3): expected-doctype-but-got-start-tag',
  '#document',
  '| <html>',
  '|   <head>',
  '|   <body>',
  '|     <p>',
  '|       "One"',
  '',
  '#data',
  'a',
  '',
  'b',
  '#errors',
  '#new-errors',
  '(1:1) x',
  '#document-fragment',
  'svg desc',
  '#script-off',
  '#document',
  '| "a',
  '',
  'b"',
  '',
  '#data',
  '<noscript>x',
  '#errors',
  '#script-on',
  '#document',
  '| <html>',
  '',
].join('\n');

test('a .dat file reads into its tests, the data without its final newline', () => {
  const tests = parseDat(DAT);
  assert.equal(tests.length, 3);
  assert.equal(tests[0].data, '<p>One<p>Two', 'the data kept the newline before #errors');
  assert.equal(tests[0].fragment, null);
  assert.equal(tests[0].script, null);
  assert.equal(tests[0].document, '| <html>\n|   <head>\n|   <body>\n|     <p>\n|       "One"\n');
  // A blank line inside the data or inside a text node is data, not a test boundary.
  assert.equal(tests[1].data, 'a\n\nb');
  assert.equal(tests[1].fragment, 'svg desc');
  assert.equal(tests[1].script, 'off');
  assert.equal(tests[1].document, '| "a\n\nb"\n');
  assert.equal(tests[2].script, 'on');
});

test('a .dat file that breaks the format is refused, not half read', () => {
  assert.throws(() => parseDat('#data\nx\n#document\n| <html>\n'), /no #errors/);
  assert.throws(() => parseDat('#data\nx\n#errors\n'), /no #document/);
  assert.throws(() => parseDat('| <html>\n'), /before the first #data/);
});

test('a case is named after its file and its 1-based place there', () => {
  assert.equal(caseName('tests1.dat', 0, null), `${CASE_PREFIX}tests1-001`);
  assert.equal(
    caseName('tests_innerHTML_1.dat', 41, 'td'),
    `${CASE_PREFIX}tests_innerhtml_1-042.frag-td`,
  );
  assert.equal(
    caseName('math.dat', 2, 'math annotation-xml'),
    `${CASE_PREFIX}math-003.frag-math-annotation-xml`,
  );
  // The runner reads the context back out of the name, namespace and all.
  assert.equal(fragmentContext(caseName('svg.dat', 0, 'svg foreignObject')), 'svg foreignObject');
  assert.equal(fragmentContext(caseName('x.dat', 0, 'tbody')), 'tbody');
});

test('scripting-on tests are left out with the reason, and numbering does not shift', () => {
  const { cases, skipped } = generate(new Map([['x.dat', DAT]]));
  assert.deepEqual([...cases.keys()], [`${CASE_PREFIX}x-001`, `${CASE_PREFIX}x-002.frag-svg-desc`]);
  assert.equal(cases.get(`${CASE_PREFIX}x-002.frag-svg-desc`).toString('utf8'), 'a\n\nb');
  assert.equal(skipped.length, 1);
  assert.equal(skipped[0].name, `${CASE_PREFIX}x-003`);
  assert.match(skipped[0].reason, /scripting/);
});

test('an input the recorder cannot hand Chrome unchanged is left out with the reason', () => {
  const { cases, skipped } = generate(
    new Map([['b.dat', '#data\n﻿x\n#errors\n#document\n| <html>\n']]),
  );
  assert.equal(cases.size, 0);
  assert.match(skipped[0].reason, /BOM/);
});

// The one thing that holds chrome.jsonl to the vendored .dat: the corpus test parses
// each record's own input, so a record whose input or context drifted from its .dat
// test would be judged on bytes html5lib never wrote, and pass.
test('drift: every derived case has a record with its input and context, and no other', () => {
  const P = CASE_PREFIX;
  const gen = new Map([
    [`${P}x-001`, Buffer.from('<p>')],
    [`${P}x-002`, Buffer.from('a\r\n\0b')],
    [`${P}x-003.frag-td`, Buffer.from('<b>')],
    [`${P}x-004.frag-td`, Buffer.from('<i>')],
  ]);
  const contexts = new Map([
    [`${P}x-001`, null],
    [`${P}x-002`, null],
    [`${P}x-003.frag-td`, 'td'],
    [`${P}x-004.frag-td`, 'td'],
  ]);
  const rec = (name, input, context) =>
    JSON.stringify({ name, ...(context ? { context } : {}), input, tree: '', serialize: '' });
  const recorded = readRecordings(
    [
      '{"chrome":"c","date":"d","runs":3}',
      rec(`${P}x-002`, 'a\r\n\0b'),
      rec(`${P}x-003.frag-td`, '<B>', 'td'),
      rec(`${P}x-004.frag-td`, '<i>', 'tr'),
      rec(`${P}x-009`, ''),
    ].join('\n') + '\n',
  );
  const problems = driftProblems(gen, recorded, contexts);
  assert.ok(
    problems.includes(`${P}x-001 has no recording in chrome.jsonl`),
    'a derived case with no record was not reported',
  );
  assert.ok(
    problems.includes(`chrome.jsonl records ${P}x-009, which no vendored test generates`),
    'a record of no derived case was not reported',
  );
  assert.ok(
    problems.includes(`${P}x-003.frag-td: chrome.jsonl's input is not the .dat's`),
    'a record whose input differs from the .dat was not reported',
  );
  assert.ok(
    problems.includes(`${P}x-004.frag-td: chrome.jsonl's context is not the .dat's`),
    'a record whose context differs from the .dat was not reported',
  );
  // CR, LF and NUL round-trip through the record: x-002 is no problem.
  assert.equal(problems.length, 4, problems.join('\n'));
  assert.throws(() => readRecordings('{"chrome":"c"}\n{"name":"x"}\n'), /chrome\.jsonl:2: not a/);
});

test('the recorded corpus is exactly what the vendored .dat files generate', () => {
  const { cases, contexts } = generate();
  const problems = driftProblems(cases, readRecordings(), contexts);
  assert.deepEqual(problems, [], 'chrome.jsonl and the .dat files disagree');
  // The exact set protects the recordings; this floor protects the inputs, without which
  // an emptied tests/dom/html5lib would generate, and so expect, nothing.
  const floor = caseFloor('tests/dom/html5lib');
  assert.ok(
    readDats().size >= floor,
    `tests/dom/html5lib has ${readDats().size} .dat files, floor ${floor}`,
  );
});

test("the cross-check sorts our element-order attributes as html5lib's format does", () => {
  const ours = [
    '| <p>',
    '|   z="1"',
    '|   a="2"',
    '|   "t"',
    '| <svg svg>',
    '|   xlink href="h"',
    '|   b="c"',
    '',
  ].join('\n');
  assert.equal(
    sortAttributes(ours),
    [
      '| <p>',
      '|   a="2"',
      '|   z="1"',
      '|   "t"',
      '| <svg svg>',
      '|   b="c"',
      '|   xlink href="h"',
      '',
    ].join('\n'),
  );
  const tests = [{ name: 'a', document: '| <p>\n|   a="2"\n|   z="1"\n' }];
  assert.deepEqual(
    crossCheck(tests, () => '| <p>\n|   z="1"\n|   a="2"\n'),
    { agree: ['a'], differ: [], unrecorded: [] },
  );
  assert.deepEqual(
    crossCheck(tests, () => '| <p>\n'),
    { agree: [], differ: ['a'], unrecorded: [] },
  );
  assert.deepEqual(
    crossCheck(tests, () => null),
    { agree: [], differ: [], unrecorded: ['a'] },
  );
});

// The recorder's writer, in-process. chrome.jsonl is compared byte for byte by the
// corpus test and rewritten by every recording, so the same recordings must always
// write the same bytes, and a reproduced recording must change nothing.
const REC = (name, over = {}) => ({
  name,
  chrome: 'Chrome 1',
  date: '2026-01-01',
  runs: 3,
  context: null,
  input: `<${name}>`,
  tree: `| <${name}>\n`,
  serialize: `<${name}>\n`,
  ...over,
});
const corpusOf = (...recs) => new Map(recs.map((r) => [r.name, r]));

test('chrome.jsonl is written header first, sorted, one key order, overrides only where they differ', () => {
  const text = formatCorpus(
    corpusOf(
      REC('b', { context: 'td' }),
      REC('a'),
      REC('c', { chrome: 'Chrome 2', date: '2026-02-02' }),
    ),
  );
  assert.equal(
    text,
    [
      '{"chrome":"Chrome 1","date":"2026-01-01","runs":3}',
      '{"name":"a","input":"<a>","tree":"| <a>\\n","serialize":"<a>\\n"}',
      '{"name":"b","context":"td","input":"<b>","tree":"| <b>\\n","serialize":"<b>\\n"}',
      '{"name":"c","chrome":"Chrome 2","date":"2026-02-02","input":"<c>","tree":"| <c>\\n","serialize":"<c>\\n"}',
      '',
    ].join('\n'),
    'chrome.jsonl was not written in its one canonical form',
  );
  // What it writes, it reads back whole: overrides filled in from the header.
  assert.deepEqual(
    parseCorpus(text).records.get('c'),
    REC('c', { chrome: 'Chrome 2', date: '2026-02-02' }),
  );
  assert.deepEqual(parseCorpus(text).records.get('a'), REC('a'));
  assert.deepEqual(parseCorpus(text).records.get('b'), REC('b', { context: 'td' }));
});

test('the header follows the build most recordings share', () => {
  const text = formatCorpus(
    corpusOf(REC('a'), REC('b', { chrome: 'Chrome 2' }), REC('c', { chrome: 'Chrome 2' })),
  );
  assert.match(text, /^{"chrome":"Chrome 2",/, 'the header is not the majority build');
  assert.match(text, /{"name":"a","chrome":"Chrome 1","input"/);
});

test('a reproduced recording keeps its record; a changed one replaces it', () => {
  const before = formatCorpus(corpusOf(REC('a'), REC('b')));
  const again = mergeRecordings(before, corpusOf(REC('a', { date: '2026-09-09' })));
  assert.equal(again, before, 'a reproduced recording rewrote its record');
  const changed = mergeRecordings(
    before,
    corpusOf(REC('a', { date: '2026-09-09', tree: '| <x>\\n' })),
  );
  assert.deepEqual(
    parseCorpus(changed).records.get('a'),
    REC('a', { date: '2026-09-09', tree: '| <x>\\n' }),
    'a changed recording did not replace its record',
  );
  assert.equal(parseCorpus(changed).records.get('b').date, '2026-01-01');
  // Same views from another input is another recording, not a reproduced one.
  const refed = mergeRecordings(before, corpusOf(REC('a', { date: '2026-09-09', input: '<A>' })));
  assert.equal(
    parseCorpus(refed).records.get('a').input,
    '<A>',
    'a recording of another input was kept as the old one',
  );
});

test('a chrome.jsonl line that is not a recording is refused', () => {
  assert.throws(() => parseCorpus('{"date":"x"}\n'), /chrome\.jsonl:1: not a header/);
  assert.throws(
    () => parseCorpus('{"chrome":"c"}\n{"name":"a","tree":""}\n'),
    /chrome\.jsonl:2: not a/,
  );
  assert.throws(
    () =>
      parseCorpus(
        '{"chrome":"c"}\n' + '{"name":"a","input":"","tree":"","serialize":""}\n'.repeat(2),
      ),
    /a recorded twice/,
  );
  // A record that does not say what Chrome was fed cannot be judged on it.
  assert.throws(
    () => parseCorpus('{"chrome":"c"}\n{"name":"a","tree":"","serialize":""}\n'),
    /chrome\.jsonl:2: not a/,
    'a record with no input was accepted',
  );
});

test('an input a JSON string cannot carry unchanged is refused, and a NUL or CR is not', () => {
  assert.equal(recordInput(Buffer.from('a\r\n\0b')), 'a\r\n\0b');
  assert.throws(
    () => recordInput(Buffer.from([0x61, 0xff])),
    /not UTF-8/,
    'invalid UTF-8 was recorded',
  );
});

// A recorder killed or out of disk mid-write must leave the last good recording.
test('a write cut short leaves the old file whole and no temporary behind', () => {
  const dir = mkdtempSync(join(tmpdir(), 'larva-corpus-write-'));
  try {
    const file = join(dir, 'chrome.jsonl');
    writeFileSync(file, 'old\n');
    assert.throws(() =>
      writeAtomic(file, 'new\n', (path, text) => {
        writeFileSync(path, text.slice(0, 2));
        throw new Error('ENOSPC');
      }),
    );
    assert.equal(readFileSync(file, 'utf8'), 'old\n', 'a failed write left a partial recording');
    assert.deepEqual(readdirSync(dir), ['chrome.jsonl'], 'a failed write left its temporary file');
    writeAtomic(file, 'new\n');
    assert.equal(readFileSync(file, 'utf8'), 'new\n');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('lava-pins.jsonl round-trips, sorted by unit', () => {
  const text =
    '{"name":"a","view":"serialize","exit":1,"stdout":""}\n' +
    '{"name":"a","view":"tree","exit":0,"stdout":"| <p>\\n"}\n';
  const pins = parsePins(text);
  assert.equal(formatPins(new Map([...pins].reverse())), text, 'the pins were not written sorted');
  assert.throws(() => parsePins('{"name":"a","view":"layout","exit":0,"stdout":""}\n'), /not a/);
});

test('the committed recordings and pins are in their canonical form', () => {
  // A hand edit that keeps the JSON valid but not canonical would be rewritten by the
  // next recording, mixing a reformat into a re-record's diff.
  const corpus = readFileSync(join(DAT_DIR, 'chrome.jsonl'), 'utf8');
  assert.equal(formatCorpus(parseCorpus(corpus).records), corpus, 'chrome.jsonl is not canonical');
  const pins = readFileSync(join(DAT_DIR, 'lava-pins.jsonl'), 'utf8');
  assert.equal(formatPins(parsePins(pins)), pins, 'lava-pins.jsonl is not canonical');
});

test('the vendored inputs carry their MIT licence', () => {
  assert.match(
    readFileSync(join(DAT_DIR, 'LICENSE'), 'utf8'),
    /Permission is hereby granted, free of charge/,
  );
});
