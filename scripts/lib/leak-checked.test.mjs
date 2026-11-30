// The leak-checked package list the mutation gate reads (scripts/lib/leak-checked.mjs).
// Which packages are on it is scripts/make-test-one.test.mjs's tripwire, deliberately
// with its own copy; this file pins only how the list is read.

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { LEAK_LIST, leakCheckedPackages } from './leak-checked.mjs';

function withList(text, fn) {
  const root = mkdtempSync(join(tmpdir(), 'lava-leak-'));
  try {
    if (text !== null) {
      mkdirSync(join(root, 'scripts'));
      writeFileSync(join(root, LEAK_LIST), text);
    }
    return fn(root);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('the list is the LEAK_CHECKED_PKGS line, comments and spacing aside', () => {
  const text = '# pkg/commented :=\nLEAK_CHECKED_PKGS :=  pkg/a pkg/b/c\tpkg/d\n';
  assert.deepEqual(
    withList(text, leakCheckedPackages),
    ['pkg/a', 'pkg/b/c', 'pkg/d'],
    'the leak list was misread',
  );
});

test('a tree without the file has no leak-checked package', () => {
  assert.deepEqual(withList(null, leakCheckedPackages), []);
});

test('a file without the line throws rather than reading as an empty list', () => {
  assert.throws(
    () => withList('LEAK_CHECKED = pkg/a\n', leakCheckedPackages),
    /has no `LEAK_CHECKED_PKGS := …` line/,
    'a malformed leak list read as no package',
  );
});
