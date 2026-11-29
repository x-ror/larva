// Tests for the html5lib corpus generator (scripts/gen-html5lib-cases.mjs) and the
// library it shares with the recorder (scripts/lib/html5lib-corpus.mjs): the .dat
// reader, the JSONL writers, the case names it gives, what it leaves out and why, the drift check that
// keeps tests/dom/html5lib/chrome.jsonl in step with the vendored inputs, and the
// cross-check's normalisation of html5lib's sorted attributes. A gate script: the drift
// check is what stops a .dat update nobody recorded — or a recording no test generates —
// from passing as if it were the corpus.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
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

test('drift: an unrecorded case and a recording of no case are each reported', () => {
  const gen = new Map([
    [`${CASE_PREFIX}x-001`, Buffer.from('<p>')],
    [`${CASE_PREFIX}x-002`, Buffer.from('<b>')],
  ]);
  const recorded = readRecordings(
    [
      '{"chrome":"c","date":"d","runs":3}',
      `{"name":"${CASE_PREFIX}x-002","tree":"","serialize":""}`,
      `{"name":"${CASE_PREFIX}x-009","tree":"","serialize":""}`,
    ].join('\n') + '\n',
  );
  assert.deepEqual(driftProblems(gen, recorded), [
    `${CASE_PREFIX}x-001 has no recording in chrome.jsonl`,
    `chrome.jsonl records ${CASE_PREFIX}x-009, which no vendored test generates`,
  ]);
  assert.throws(() => readRecordings('{"chrome":"c"}\n{"name":"x"}\n'), /chrome\.jsonl:2: not a/);
});

test('the recorded corpus is exactly what the vendored .dat files generate', () => {
  const problems = driftProblems(generate().cases, readRecordings());
  assert.deepEqual(problems, [], 'chrome.jsonl and the .dat files name different cases');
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
  tree: `| <${name}>\n`,
  serialize: `<${name}>\n`,
  ...over,
});
const corpusOf = (...recs) => new Map(recs.map((r) => [r.name, r]));

test('chrome.jsonl is written header first, sorted, one key order, overrides only where they differ', () => {
  const text = formatCorpus(
    corpusOf(REC('b'), REC('a'), REC('c', { chrome: 'Chrome 2', date: '2026-02-02' })),
  );
  assert.equal(
    text,
    [
      '{"chrome":"Chrome 1","date":"2026-01-01","runs":3}',
      '{"name":"a","tree":"| <a>\\n","serialize":"<a>\\n"}',
      '{"name":"b","tree":"| <b>\\n","serialize":"<b>\\n"}',
      '{"name":"c","chrome":"Chrome 2","date":"2026-02-02","tree":"| <c>\\n","serialize":"<c>\\n"}',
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
});

test('the header follows the build most recordings share', () => {
  const text = formatCorpus(
    corpusOf(REC('a'), REC('b', { chrome: 'Chrome 2' }), REC('c', { chrome: 'Chrome 2' })),
  );
  assert.match(text, /^{"chrome":"Chrome 2",/, 'the header is not the majority build');
  assert.match(text, /{"name":"a","chrome":"Chrome 1","tree"/);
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
});

test('a chrome.jsonl line that is not a recording is refused', () => {
  assert.throws(() => parseCorpus('{"date":"x"}\n'), /chrome\.jsonl:1: not a header/);
  assert.throws(
    () => parseCorpus('{"chrome":"c"}\n{"name":"a","tree":""}\n'),
    /chrome\.jsonl:2: not a/,
  );
  assert.throws(
    () => parseCorpus('{"chrome":"c"}\n' + '{"name":"a","tree":"","serialize":""}\n'.repeat(2)),
    /a recorded twice/,
  );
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
