// node:test view of scripts/check-odin-graph.mjs: one fixture tree per rule, clean except
// for the one defect the rule exists to catch, plus the real tree and the CLI's wiring.
//
// Run: node --test scripts/check-odin-graph.test.mjs   (or `make test-scripts`)

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { checkOdinGraph, odinImports } from './lib/odin-graph-check.mjs';

const ROOT = dirname(import.meta.dirname);
const LAYERS = { 'pkg/low': [], 'pkg/testutil': [], 'pkg/high': ['pkg/low'] };
const CLEAN = {
  'pkg/low/low.odin': 'package low\nimport "core:fmt"\n',
  'pkg/testutil/t.odin': 'package testutil\n',
  'pkg/high/high.odin': 'package high\nimport low "lava:pkg/low"\n',
  'pkg/high/high_test.odin': 'package high\nimport "lava:pkg/testutil"\n',
};

function tree(overrides) {
  const root = mkdtempSync(join(tmpdir(), 'odin-graph-'));
  for (const [path, text] of Object.entries({ ...CLEAN, ...overrides })) {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), text);
  }
  return root;
}

function check(overrides, layers = LAYERS) {
  const root = tree(overrides);
  try {
    return checkOdinGraph(root, layers).map((v) => `${v.rule} ${v.where}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('clean fixture has no violations', () => {
  assert.deepEqual(check({}), []);
});

test('the real tree is clean', () => {
  assert.deepEqual(checkOdinGraph(ROOT), []);
});

test('layer: an import the table does not allow', () => {
  const up = 'package low\nimport "lava:pkg/high"\n';
  assert.deepEqual(
    check({ 'pkg/low/up.odin': up }),
    ['layer pkg/low/up.odin:2'],
    'an upward import was not reported',
  );
});

test('layer: a test file is held to its layer too', () => {
  const up = 'package low\nimport "lava:pkg/high"\n';
  assert.deepEqual(check({ 'pkg/low/up_test.odin': up }), ['layer pkg/low/up_test.odin:2']);
});

test('layer: only a test may import testutil', () => {
  const src = 'package low\nimport "lava:pkg/testutil"\n';
  assert.deepEqual(
    check({ 'pkg/low/x.odin': src }),
    ['layer pkg/low/x.odin:2'],
    "a production file's testutil import was not reported",
  );
});

test('unlisted: a package the table does not name', () => {
  assert.deepEqual(check({ 'pkg/low/sub/s.odin': 'package sub\n' }), ['unlisted pkg/low/sub']);
});

test('unresolved: a lava: import of no package', () => {
  const src = 'package high\nimport "lava:pkg/gone"\n';
  assert.deepEqual(check({ 'pkg/high/x.odin': src }), ['unresolved pkg/high/x.odin:2']);
});

test('relative: an import without a collection', () => {
  const src = 'package high\nimport "../low"\n';
  assert.deepEqual(check({ 'pkg/high/x.odin': src }), ['relative pkg/high/x.odin:2']);
});

test("test-init: a test file's init proc without #+test", () => {
  const src = (tag, attr) => `#+build linux\n${tag}package low\n\n${attr}\nf :: proc() {}\n`;
  const run = (tag, attr) => check({ 'pkg/low/x_test.odin': src(tag, attr) });
  for (const attr of [
    '@(init)',
    '@(init, private = "file")',
    '@(private = "file", init)',
    '@init',
    '@(fini)',
  ]) {
    assert.deepEqual(
      run('', attr),
      ['test-init pkg/low/x_test.odin'],
      `an untagged ${attr} was not reported`,
    );
    assert.deepEqual(run('#+test\n', attr), [], `a tagged ${attr} was reported`);
  }
  for (const attr of [
    '@(\n\tinit,\n)',
    '@(private) @(init)',
    'when true {\n\t@(init)',
    '/* c */ @ (init)',
  ]) {
    assert.deepEqual(run('', attr), ['test-init pkg/low/x_test.odin'], `${attr} was missed`);
  }
  // A tag below the package clause, or in a comment, is not one.
  assert.deepEqual(
    run('', 'X :: `\n#+test\n`\n@(init)'),
    ['test-init pkg/low/x_test.odin'],
    'a tag below the package clause counted',
  );
  assert.deepEqual(
    run('/*\n#+test\n*/\n', '@(init)'),
    ['test-init pkg/low/x_test.odin'],
    'a tag in a comment counted',
  );
  assert.deepEqual(run('', '@(private = "file")'), []);
  // A production file's init is production's.
  assert.deepEqual(check({ 'pkg/low/x.odin': src('', '@(init)') }), []);
});

test('stale: an edge no source uses, a test file not counting', () => {
  const overrides = {
    'pkg/high/high.odin': 'package high\n',
    'pkg/high/high_test.odin': 'package high\nimport "lava:pkg/low"\n',
  };
  assert.deepEqual(check(overrides), ['stale pkg/high'], 'a test import kept the edge alive');
});

test('stale: a listed package with no source', () => {
  assert.deepEqual(check({}, { ...LAYERS, 'pkg/gone': [] }), ['stale pkg/gone']);
});

test('imports in comments and strings are not imports', () => {
  const src = [
    'package p',
    '// import "lava:a"',
    '/* import "lava:b" /* nested */ import "lava:c"',
    '*/ import d "lava:d"',
    'S :: `',
    'import "lava:e"`',
    'T :: "\\"import" + "lava:f"',
    "Q :: '\"'",
    'foreign import lib "system:z"',
    'import "lava:g"; import h "lava:h"',
  ].join('\n');
  assert.deepEqual(odinImports(src), [
    { path: 'lava:d', line: 4 },
    { path: 'lava:g', line: 10 },
    { path: 'lava:h', line: 10 },
  ]);
});

test('the CLI prints each violation and exits 1', () => {
  const root = tree({});
  try {
    const cli = join(import.meta.dirname, 'check-odin-graph.mjs');
    const bad = spawnSync(process.execPath, [cli, root], { encoding: 'utf8', timeout: 60_000 });
    assert.equal(bad.status, 1, `violations exited ${bad.status}: ${bad.stderr}`);
    assert.match(bad.stderr, /unlisted: pkg\/low /);
    const good = spawnSync(process.execPath, [cli, ROOT], { encoding: 'utf8', timeout: 60_000 });
    assert.equal(good.status, 0, good.stderr);
    assert.match(good.stdout, /^OK: /);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
