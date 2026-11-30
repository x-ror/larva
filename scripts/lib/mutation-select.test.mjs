// The --changed selection rule (scripts/lib/mutation-select.mjs), in-process: changed
// paths in, selected entry names out. The runner's own --changed tests
// (run-mutations.test.mjs) keep what needs git: the diff it takes, renames, untracked
// files and the base.

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { MACHINERY, MAKE_GATE_INPUTS, selectChanged, under } from './mutation-select.mjs';

const at = (name, gate, source) => ({ name, gate, source });

// One entry per way a gate reads the tree. Sources sit where no row below touches them,
// except where a row is about the source.
const ENTRIES = [
  at('runtime', 'odin:pkg/runtime:lava_runtime.a', 'pkg/runtime/a.odin'),
  at('cookie', 'odin:pkg/http/cookie:larva_cookie.b', 'pkg/http/cookie/b.odin'),
  at('http make', 'make:test-http-odin', 'pkg/http/content_coding.odin'),
  at('http odin', 'odin:pkg/http:larva_http.c', 'pkg/http/transfer_linux.odin'),
  at('h2 smoke', 'make:test-page-fetch-h2-smoke', 'pkg/runtime/fetch.odin'),
  at('corpus', 'odin:pkg/html:larva_html.html5lib_corpus_matches_chrome', 'pkg/html/parser.odin'),
  at('html other', 'odin:pkg/html:larva_html.other', 'pkg/html/node.odin'),
  at('html make', 'make:test-html-odin', 'pkg/html/select.odin'),
  at('node', 'node-test:scripts/x.test.mjs', 'scripts/x.mjs'),
  at('web', 'web:a', 'pkg/runtime/js/internal/a.js'),
];
const ALL = ENTRIES.map((e) => e.name);
const before = new Set(ENTRIES.map((e) => JSON.stringify(e)));
const pick = (paths, entries = ENTRIES, base = before) =>
  selectChanged(entries, { changed: new Set(paths), before: base }).kept.map((e) => e.name);

// [changed paths, the entries they must select, why]
const TABLE = [
  // Audit F2: a make: gate saw only the Makefile, so editing the test file its recipe
  // runs selected none of the 60 make:test-http-odin entries.
  [['pkg/http/content_coding_test.odin'], ['http make', 'http odin'], 'a pkg/http test file'],
  // Audit F2: compiled into pkg/http's tests and served by the h2 smoke; selected 0.
  [
    ['tests/headers/chrome-158-linux.h2.json'],
    ['http make', 'http odin', 'h2 smoke'],
    'a recorded header set',
  ],
  // Audit F9: a string prefix made a package claim the packages nested under it.
  [['pkg/http/cookie/jar_test.odin'], ['cookie', 'http make'], 'a nested package test file'],
  [['pkg/runtime/page_test.odin'], ['runtime'], 'a pkg/runtime test file'],
  [['pkg/runtime/testdata/deferred-chrome/case.js'], ['runtime'], "a package's testdata/"],
  [['pkg/http/testdata/h2/ca.pem'], ['http make', 'http odin', 'h2 smoke'], 'the h2 test CA'],
  [['tests/dom/html5lib/tests1.dat'], ['corpus', 'html make'], 'a corpus input'],
  [['pkg/runtime/fetch.odin'], ['h2 smoke'], "an entry's source"],
  [['scripts/run-page-fetch-h2-smoke.mjs'], ['h2 smoke'], "a smoke's own script"],
  // Not a test file: an odin: gate's package code is its entries' sources, not its gate.
  [['pkg/runtime/page.odin'], [], 'a non-test source no entry names'],
  [['Makefile'], ['http make', 'h2 smoke', 'html make'], 'the Makefile, every make: recipe'],
  ...MACHINERY.map((f) => [[f], ALL, `machinery ${f}`]),
];

for (const [paths, want, why] of TABLE) {
  test(`--changed: ${why} (${paths.join(', ')}) selects ${want.length ? want.join(', ') : 'nothing'}`, () => {
    assert.deepEqual(pick(paths), want, `${paths.join(', ')} selected the wrong entries`);
  });
}

test('--changed names the machinery that made it select everything', () => {
  const r = selectChanged(ENTRIES, { changed: new Set(['scripts/build.sh', 'x']), before });
  assert.deepEqual(r.machinery, ['scripts/build.sh']);
});

test('--changed keeps a new or edited entry whatever the diff', () => {
  const edited = { ...ENTRIES[0], why: 'edited' };
  assert.deepEqual(pick([], [edited, ...ENTRIES.slice(1)]), ['runtime']);
});

test('--changed keeps a make: entry whose target has no inputs row, on any diff', () => {
  // The table cannot say what such a recipe reads; selecting it costs one entry's
  // minutes, skipping it reports a pass nobody earned.
  const odd = at('odd', 'make:not-a-target', 'x/y.odin');
  assert.deepEqual(
    pick(['unrelated/file'], [odd], new Set([JSON.stringify(odd)])),
    ['odd'],
    'a make: target with no inputs row was dropped',
  );
});

test('every make: target the real manifest uses has an inputs row', () => {
  // Without one, the target's entries ride along on every diff (see above): safe, but a
  // silent full run of them. A new target in the manifest needs a row in the same change.
  const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
  const { mutations } = JSON.parse(readFileSync(join(root, 'tests/mutation-manifest.json')));
  const targets = new Set(
    mutations.filter((m) => m.gate.startsWith('make:')).map((m) => m.gate.slice(5)),
  );
  const missing = [...targets].filter((t) => MAKE_GATE_INPUTS[t] === undefined);
  assert.deepEqual(missing, [], 'make: targets with no MAKE_GATE_INPUTS row');
});

test('under() compares whole path segments', () => {
  assert.ok(under('pkg/http/cookie/x.odin', 'pkg/http/'));
  assert.ok(!under('pkg/runtime-x/a.odin', 'pkg/runtime/'));
  assert.ok(!under('pkg/runtime/a.odin', 'pkg/run'));
  assert.ok(under('tests/dom/known-gaps.txt', 'tests/dom/known-gaps.txt'));
  assert.ok(!under('tests/dom/known-gaps.txt.bak', 'tests/dom/known-gaps.txt'));
});

test('a MAKE_GATE_INPUTS packages row names exactly the packages its recipe tests', () => {
  // Read from the recipe itself: `make -n` prints the `odin test <pkg>` lines it would
  // run (native-deps marked old, so nothing is built). A package added to the target
  // and not to the row would have its test edits miss that target's entries.
  const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
  const env = { ...process.env };
  for (const k of ['MAKEFLAGS', 'MAKELEVEL', 'MFLAGS']) delete env[k];
  for (const [target, row] of Object.entries(MAKE_GATE_INPUTS)) {
    if (!row.packages) continue;
    const r = spawnSync('make', ['-s', '-n', '-o', 'native-deps', target, 'ODIN=odin'], {
      cwd: root,
      env,
      encoding: 'utf8',
    });
    assert.equal(r.status, 0, `make -n ${target}: ${r.stderr}`);
    const built = [...r.stdout.matchAll(/^odin test (\S+)/gm)].map((m) => m[1]);
    assert.deepEqual(
      [...row.packages].sort(),
      built.sort(),
      `MAKE_GATE_INPUTS['${target}'].packages disagrees with its recipe`,
    );
  }
});
