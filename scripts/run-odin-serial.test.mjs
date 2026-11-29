// Tests for scripts/run-odin-serial.mjs. The lane's one job is that every serial test
// RUNS on one thread; each case below is a way it could pass having run fewer.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { serialPlan, verdict } from './run-odin-serial.mjs';

function tree(files) {
  const root = mkdtempSync(join(tmpdir(), 'odin-serial-'));
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(join(root, path, '..'), { recursive: true });
    writeFileSync(join(root, path), text);
  }
  return root;
}

const SRC = (pkg, ...names) =>
  `package ${pkg}\n\nimport "core:testing"\n\n` +
  names.map((n) => `@(test)\n${n} :: proc(t: ^testing.T) {\n}\n`).join('\n');

test('the plan holds every @(test) of every *_serial_test.odin, per package, plus the canaries', () => {
  const root = tree({
    'pkg/a/x_serial_test.odin': SRC('pkg_a', 'a_one', 'a_two'),
    'pkg/a/y_serial_test.odin': SRC('pkg_a', 'a_three'),
    'pkg/a/plain_test.odin': SRC('pkg_a', 'a_parallel', 'a_canary'),
    'pkg/b/deep/z_serial_test.odin': SRC('pkg_b', 'b_one'),
    'pkg/c/c_test.odin': SRC('pkg_c', 'c_parallel'),
  });
  try {
    const plan = serialPlan(root, { 'pkg/a': ['a_canary'] });
    assert.deepEqual(plan, [
      { dir: 'pkg/a', pkg: 'pkg_a', names: ['a_one', 'a_two', 'a_three', 'a_canary'] },
      { dir: 'pkg/b/deep', pkg: 'pkg_b', names: ['b_one'] },
    ]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('a canary no *_test.odin of its package declares is refused, not dropped', () => {
  const root = tree({ 'pkg/a/x_serial_test.odin': SRC('pkg_a', 'a_one') });
  try {
    assert.throws(() => serialPlan(root, { 'pkg/a': ['gone'] }), /gone/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('no serial file anywhere is refused: an empty lane would pass on nothing', () => {
  const root = tree({ 'pkg/c/c_test.odin': SRC('pkg_c', 'c_parallel') });
  try {
    assert.throws(() => serialPlan(root, {}), /no \*_serial_test\.odin/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('the runner reporting exactly the planned count, all green, passes', () => {
  assert.equal(verdict('Finished 3 tests in 1.2s. All tests were successful.\n', 3).ok, true);
  assert.equal(verdict('Finished 1 test in 2ms. The test was successful.\n', 1).ok, true);
});

test('fewer tests than planned fails: a name that matched nothing never ran', () => {
  const v = verdict('Finished 2 tests in 1.2s. All tests were successful.\n', 3);
  assert.equal(v.ok, false, 'a run of fewer tests than planned passed');
  assert.match(v.detail, /ran 2 of 3/);
});

test('a serial test that logs a skip fails: the binary was not built single-threaded', () => {
  const out =
    '[INFO ] skipped: /proc/self/fd is process-wide\nFinished 3 tests in 1s. All tests were successful.\n';
  const v = verdict(out, 3);
  assert.equal(v.ok, false, 'a serial run with a skipped test passed');
  assert.match(v.detail, /skip/);
});

test('no summary line fails', () => {
  assert.equal(verdict('Segmentation fault\n', 3).ok, false);
});
