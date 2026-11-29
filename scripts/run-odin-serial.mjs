#!/usr/bin/env node
// `make test-odin-serial`: the Odin tests that read or change process-wide state, on ONE
// runner thread (CLAUDE.md §6). They live in *_serial_test.odin files in the package
// they test; under the default thread pool each of them skips, and logs that it skips,
// because every other test's descriptors, VMs and fd 2 writes land in what it observes.
//
// This replaced a SERIAL=1 sweep of every cmd/lava test (41 s, one local run, 16
// cores). The sweep's stated reason was that only one thread makes several eval call
// sites share a thread; but core/testing's runner is a pool of min(cores, tests)
// threads that re-queues tests onto the same workers (runner.odin:608-615, :934 at the
// .odin-version pin), so every parallel run already shares threads. What one thread
// still uniquely gives is an exclusive process, which is what the census tests need.
// Two canaries of the #317 shared-thread shapes ride along anyway, cheaply.
//
// Per package: the names come from the @(test) procs of its *_serial_test.odin files
// (plus that package's canaries), go to the binary as ODIN_TEST_NAMES, and the run
// fails unless the runner reports exactly that many tests, all green, none skipped. A
// name that matches nothing is otherwise silently not run.
//
// -define, NOT an environment variable: core/testing reads ODIN_TEST_THREADS and
// ODIN_TEST_NAMES through #config at COMPILE time, and an env var of the same name is
// ignored — the binary keeps one thread per core and the census tests skip. That
// shipped once, green on 16 threads; the skip check below is what catches it now.
//
// Usage: node scripts/run-odin-serial.mjs        (ODIN=<compiler>, default `odin`)

import { readdirSync, readFileSync, statSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join, dirname, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');

// The two shapes #317 fixed — a thread-lived table bound to a per-test allocator, a
// cache keyed by a recycled JSGlobalContext address — run here as well as in the
// threaded lane.
export const CANARIES = {
  'pkg/runtime': ['repeated_eval_stays_correct', 'timer_binding_frees_through_its_own_allocator'],
};

const TEST_RE = /^@\(test\)\n([A-Za-z_][A-Za-z0-9_]*) :: proc/gm;

function walk(dir, out) {
  for (const name of readdirSync(dir).sort()) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) walk(p, out);
    else if (name.endsWith('_test.odin')) out.push(p);
  }
  return out;
}

const posix = (p) => p.split(sep).join('/');

/**
 * The serial lane's plan: one entry per package that has a *_serial_test.odin, in
 * path order, with its package clause and the test names to run.
 * @param {string} root
 * @param {Record<string, string[]>} canaries  package dir → extra test names
 * @returns {{dir: string, pkg: string, names: string[]}[]}
 */
export function serialPlan(root, canaries = CANARIES) {
  const byDir = new Map();
  for (const top of ['cmd', 'pkg']) {
    let files = [];
    try {
      files = walk(join(root, top), []);
    } catch {
      continue;
    }
    for (const f of files) {
      const dir = posix(relative(root, dirname(f)));
      if (!byDir.has(dir)) byDir.set(dir, { serial: [], all: new Set(), pkg: null });
      const e = byDir.get(dir);
      const src = readFileSync(f, 'utf8');
      e.pkg ??= src.match(/^package ([A-Za-z_][A-Za-z0-9_]*)/m)?.[1] ?? null;
      const names = [...src.matchAll(TEST_RE)].map((m) => m[1]);
      for (const n of names) e.all.add(n);
      if (f.endsWith('_serial_test.odin')) e.serial.push(...names);
    }
  }
  const plan = [];
  for (const [dir, e] of [...byDir].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))) {
    if (e.serial.length === 0) continue;
    const extra = canaries[dir] ?? [];
    for (const n of extra) {
      if (!e.all.has(n)) throw new Error(`canary ${n}: no *_test.odin in ${dir} declares it`);
    }
    plan.push({ dir, pkg: e.pkg, names: [...e.serial, ...extra] });
  }
  for (const dir of Object.keys(canaries)) {
    if (!plan.some((p) => p.dir === dir))
      throw new Error(`canaries for ${dir}, which has no *_serial_test.odin`);
  }
  if (plan.length === 0) throw new Error('no *_serial_test.odin under cmd/ or pkg/');
  return plan;
}

/**
 * Whether one package's run ran exactly `expected` tests, all green, none skipped.
 * @param {string} output  the runner's stdout+stderr
 * @param {number} expected
 * @returns {{ok: boolean, detail: string}}
 */
export function verdict(output, expected) {
  const m = output.match(
    /Finished (\d+) tests? in .*?\. (All tests were successful|The test was successful)\./,
  );
  if (!m) return { ok: false, detail: 'no all-green summary line from the runner' };
  const ran = Number(m[1]);
  if (ran !== expected)
    return { ok: false, detail: `ran ${ran} of ${expected} planned serial tests` };
  const skip = output.split('\n').find((l) => /skip/i.test(l));
  if (skip) return { ok: false, detail: `a serial test skipped on one thread: ${skip.trim()}` };
  return { ok: true, detail: `${ran} tests` };
}

function main() {
  const odin = process.env.ODIN ?? 'odin';
  let failed = 0;
  for (const { dir, pkg, names } of serialPlan(ROOT)) {
    const argv = [
      'test',
      join(ROOT, dir),
      `-collection:lava=${ROOT}`,
      '-define:ODIN_TEST_THREADS=1',
      `-define:ODIN_TEST_NAMES=${names.map((n) => `${pkg}.${n}`).join(',')}`,
    ];
    console.log(
      `${odin} test ${dir} -define:ODIN_TEST_THREADS=1 (${names.length} tests: ${names.join(', ')})`,
    );
    const r = spawnSync(odin, argv, { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 << 20 });
    const out = (r.stdout ?? '') + (r.stderr ?? '');
    process.stdout.write(out);
    const v = verdict(out, names.length);
    if (r.status !== 0 || !v.ok) {
      failed++;
      console.error(
        `test-odin-serial: ${dir}: ${v.ok ? `odin test exited ${r.status}` : v.detail}`,
      );
    } else {
      console.log(`test-odin-serial: ${dir}: ${v.detail}`);
    }
  }
  if (failed) process.exit(1);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main();
