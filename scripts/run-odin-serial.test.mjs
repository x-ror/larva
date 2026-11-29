// Tests for scripts/run-odin-serial.mjs. The lane's one job is that every serial test
// RUNS on one thread; each case below is a way it could pass having run fewer.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readFileSync, chmodSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join, dirname, delimiter } from 'node:path';
import { fileURLToPath } from 'node:url';
import { serialPlan, verdict, judge } from './run-odin-serial.mjs';

const SCRIPT = join(dirname(fileURLToPath(import.meta.url)), 'run-odin-serial.mjs');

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
    assert.throws(
      () => serialPlan(root, { 'pkg/a': ['gone'] }),
      /gone/,
      'a canary no test file declares was accepted',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('no serial file anywhere is refused: an empty lane would pass on nothing', () => {
  const root = tree({ 'pkg/c/c_test.odin': SRC('pkg_c', 'c_parallel') });
  try {
    assert.throws(
      () => serialPlan(root, {}),
      /no \*_serial_test\.odin/,
      'a plan with no serial file was accepted',
    );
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
  assert.equal(verdict('Segmentation fault\n', 3).ok, false, 'a run with no summary line passed');
});

test('canaries for a package with no serial file are refused, not run nowhere', () => {
  const root = tree({
    'pkg/a/x_serial_test.odin': SRC('pkg_a', 'a_one'),
    'pkg/b/b_test.odin': SRC('pkg_b', 'b_canary'),
  });
  try {
    assert.throws(
      () => serialPlan(root, { 'pkg/b': ['b_canary'] }),
      /canaries for pkg\/b/,
      'canaries for a package with no serial file were dropped',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('a one-thread skip guard outside *_serial_test.odin is refused: it would never assert', () => {
  const guarded =
    'package pkg_a\n\nimport "core:testing"\n\n@(test)\na_census :: proc(t: ^testing.T) {\n' +
    '\twhen testutil.RUNNER_THREADS != 1 {\n\t\treturn\n\t}\n}\n';
  const root = tree({
    'pkg/a/x_serial_test.odin': SRC('pkg_a', 'a_one'),
    'pkg/a/census_test.odin': guarded,
  });
  try {
    assert.throws(
      () => serialPlan(root, {}),
      /census_test\.odin skips unless the runner has one thread/,
      'a guarded test outside the serial lane was accepted',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// Every shape that reads the runner's thread count, not only the one the lane's own
// files use: eventloop_worker_pool_test.odin guards with `when TEST_THREADS == 1`.
test("every guard on the runner's thread count outside *_serial_test.odin is refused", () => {
  for (const guard of [
    'when TEST_THREADS == 1 {',
    'when ODIN_TEST_THREADS > 1 {',
    'when testutil.RUNNER_THREADS == 1 {',
    'if RUNNER_THREADS != 1 {',
  ]) {
    const root = tree({
      'pkg/a/x_serial_test.odin': SRC('pkg_a', 'a_one'),
      'pkg/a/census_test.odin':
        'package pkg_a\n\nimport "core:testing"\n\n@(test)\na_census :: proc(t: ^testing.T) {\n' +
        `\t${guard}\n\t\treturn\n\t}\n}\n`,
    });
    try {
      assert.throws(
        () => serialPlan(root, {}),
        /census_test\.odin skips unless the runner has one thread/,
        `a test guarded by \`${guard}\` outside the serial lane was accepted`,
      );
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }
});

test('the exit status and the summary are each checked on their own', () => {
  const green = 'Finished 3 tests in 1s. All tests were successful.\n';
  assert.equal(judge(0, green, 3).ok, true);
  assert.equal(judge(1, green, 3).ok, false, 'a crash after an all-green summary passed');
  assert.equal(
    judge(0, 'Finished 3 tests in 1s. 1 test failed.\n', 3).ok,
    false,
    'a zero exit with a failing summary passed',
  );
});

// The CLI against a stub `odin` on PATH: what reaches the compiler is the lane. Without
// -define:ODIN_TEST_THREADS=1 the census tests skip; without the derived names it runs
// whatever the package holds.
test('the CLI builds each package with one runner thread and exactly the planned names', () => {
  const bin = mkdtempSync(join(tmpdir(), 'odin-stub-'));
  const log = join(bin, 'argv.jsonl');
  try {
    writeFileSync(
      join(bin, 'odin'),
      '#!/usr/bin/env node\n' +
        "const fs = require('fs');\n" +
        'const argv = process.argv.slice(2);\n' +
        'fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(argv) + "\\n");\n' +
        "const names = (argv.find((a) => a.startsWith('-define:ODIN_TEST_NAMES=')) ?? '=').split('=')[1].split(',');\n" +
        'console.log(`Finished ${names.length} tests in 1s. All tests were successful.`);\n',
    );
    chmodSync(join(bin, 'odin'), 0o755);
    const env = { ...process.env, PATH: bin + delimiter + process.env.PATH, STUB_LOG: log };
    delete env.ODIN;
    delete env.NODE_TEST_CONTEXT;
    const r = spawnSync(process.execPath, [SCRIPT], { encoding: 'utf8', env });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    const calls = readFileSync(log, 'utf8')
      .trim()
      .split('\n')
      .map((l) => JSON.parse(l));
    const root = join(dirname(SCRIPT), '..');
    const plan = serialPlan(root);
    assert.equal(calls.length, plan.length, 'one odin call per package of the plan');
    for (const [i, { dir, pkg, names }] of plan.entries()) {
      const argv = calls[i];
      assert.ok(
        argv.includes('-define:ODIN_TEST_THREADS=1'),
        `${dir}: built without one runner thread`,
      );
      assert.ok(
        argv.includes(`-define:ODIN_TEST_NAMES=${names.map((n) => `${pkg}.${n}`).join(',')}`),
        `${dir}: ODIN_TEST_NAMES is not the derived list`,
      );
    }
  } finally {
    rmSync(bin, { recursive: true, force: true });
  }
});
