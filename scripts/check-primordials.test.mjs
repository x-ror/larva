// node:test view of the pollution ratchet's fixtures.
//
// The SAME table also gates the ratchet itself (lib/primordials-fixtures.mjs is
// imported by check-primordials.mjs, which refuses to report on the tree — or to
// rebaseline — when a fixture regresses). That fail-closed property is the point
// and does not move here. What this file adds is what a bespoke runner loop was
// never going to give: one named subtest per fixture, a real diff on failure, and
// `--test-name-pattern` to run a single case while iterating on a detector.
//
// Run: node --test scripts/       (or `make test-scripts`)
//
// These are node:test, not a hand-rolled harness. The repo had no runner for
// `scripts/` and that absence was mistaken for a constraint once; node:test ships
// in the Node the repo already requires, so there was never anything to build.

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  appendFileSync,
  chmodSync,
  cpSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { KINDS, countSource, countFile, walkDir, JS_DIR, ROOT } from './lib/primordials-detect.mjs';
import { SELF_TEST, E } from './lib/primordials-fixtures.mjs';
import { scanTree } from './lib/primordials-scan.mjs';
import { totals } from './lib/primordials-baseline.mjs';

test('detector fixtures', async (t) => {
  for (const fixture of SELF_TEST) {
    await t.test(fixture.name, () => {
      const { hits } = countSource(fixture.src, fixture.name, { eager: !fixture.lazy });
      const actual = E();
      for (const h of hits) actual[h.kind]++;
      // Exact per-class counts. An `includes`-style assertion passes while the
      // detector ALSO over-fires, which is how a `length`-in-ACCESSOR regression
      // and a double-count both survived the previous harness.
      assert.deepEqual(
        actual,
        fixture.expect,
        `hits: ${hits.map((h) => `${h.kind}@${h.line} ${h.name}`).join(', ') || 'none'}`,
      );
      if (fixture.expectLine !== undefined && hits.length > 0) {
        assert.equal(hits[0].line, fixture.expectLine, 'line attribution');
      }
    });
  }
});

// Every fixture must be reachable by the class it claims to pin: a table where
// some class has only negatives would let that detector be deleted silently.
test('every class has at least one positive fixture', () => {
  const covered = new Set();
  for (const fixture of SELF_TEST) {
    for (const kind of KINDS) if (fixture.expect[kind] > 0) covered.add(kind);
  }
  assert.deepEqual([...covered].sort(), [...KINDS].sort());
});

// The detector must parse every file it is responsible for. A parse failure is a
// hard error rather than a zero count — a scanner silently reporting 0 sites on a
// file it could not read is the failure mode this tool exists to prevent — so
// this catches a syntax level acorn does not know about before it reaches CI.
test('every scanned file parses', () => {
  const files = walkDir(JS_DIR);
  assert.ok(files.length > 0, 'walkDir found no files to scan');
  for (const file of files) {
    assert.doesNotThrow(() => countFile(file), `${file} did not parse`);
  }
});

// The detector fixtures above pass `eager` in by hand, so they cannot see the
// ratchet's own eager/lazy classification — lib/primordials-scan.mjs's `isEager`
// over lib/js-graph.mjs's `eagerModules`. That path used to be pinned only by the
// real tree: a mutant scoring every module eager re-exempted some lazy module's
// module-eval capture and the baseline comparison caught it. Once #430 left no
// lazy module with such a capture, the mutant changed no count and survived. A
// fixture tree keeps the classification honest whatever the real tree holds: the
// loader's top-level req() makes one module eager, a second is reached by nothing
// the loader runs, and both open with the same `var S = String;`.
test('ratchet scan: a lazy module-eval capture counts as global, an eager one does not', () => {
  const root = mkdtempSync(join(tmpdir(), 'primordials-scan-'));
  const files = {
    'pkg/runtime/js/bootstrap/loader.js':
      "(function () { var S = String; function req(name) { return name; } req('internal/eager'); return req; });",
    'pkg/runtime/js/internal/eager.js':
      '(function (require, module) { var S = String; module.exports = S; });',
    'pkg/runtime/js/internal/lazy.js':
      '(function (require, module) { var S = String; module.exports = S; });',
  };
  try {
    for (const [rel, src] of Object.entries(files)) {
      mkdirSync(dirname(join(root, rel)), { recursive: true });
      writeFileSync(join(root, rel), src);
    }
    const { counts } = scanTree(root);
    assert.deepEqual(Object.keys(counts).sort(), [
      'bootstrap/loader.js',
      'internal/eager.js',
      'internal/lazy.js',
    ]);
    assert.equal(
      counts['internal/lazy.js'].global,
      1,
      'eager classification: lazy module internal/lazy.js scored as eager',
    );
    assert.equal(
      counts['internal/eager.js'].global,
      0,
      'eager module internal/eager.js scored as lazy',
    );
    assert.equal(counts['bootstrap/loader.js'].global, 0, 'bootstrap/loader.js scored as lazy');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// The CLI itself must report. It once sat behind an "am I the entry point?" guard
// so this file could import its scan, and that guard failed OPEN: run through a
// symlink, argv[1] no longer matched import.meta.url, the body never ran, and the
// gate exited 0 having printed nothing. The scan now lives in lib/ and the CLI has
// no guard; this pins both the plain invocation and the symlinked one, since an
// exit code alone cannot tell "checked and passed" from "never checked".
//
// Nor can the OK line by itself: a CLI that printed a bare OK passed this test
// too. What this test pins is narrow: the figures in the OK line equal what this
// process scans off the same tree. The real tree is clean and the fixtures pass, so
// no failing branch is reached here; a CLI that echoes the baseline's own totals
// instead of scanning (equal on a passing tree by definition), skips selfTest(), or
// skips compare() passes it. Those three are pinned by the sandbox tests below:
// "...fails and names the file when a scanned module gains a site" (echo, compare)
// and "...refuses to report when its self-test fails" (selfTest).
//
// The spawn is bounded so a hung CLI fails this test by name rather than hanging the
// suite: the CLI takes ~0.2 s wall here (`time`, three runs), so 60 s only trips on a
// real hang.
const SPAWN_TIMEOUT_MS = 60_000;
function run(label, bin, args) {
  // SIGKILL, not the default SIGTERM: a child that traps SIGTERM outlives the timeout
  // and spawnSync waits on it, so the bound would not bound anything (measured: a
  // SIGTERM-trapping child with an 8 s sleep held a 500 ms timeout for 8020 ms; with
  // SIGKILL it returned ETIMEDOUT at 504 ms).
  const r = spawnSync(bin, args, {
    encoding: 'utf8',
    timeout: SPAWN_TIMEOUT_MS,
    killSignal: 'SIGKILL',
  });
  // The error first: a timeout AND an overflowed maxBuffer (ENOBUFS) both kill the
  // child with SIGTERM, so reading the signal alone misnames the second as an outside
  // kill. ENOENT passes through untouched, for the caller's own missing-binary message.
  if (r.error && r.error.code !== 'ENOENT') {
    assert.fail(
      r.error.code === 'ETIMEDOUT'
        ? `${label} timed out after ${SPAWN_TIMEOUT_MS} ms`
        : `${label} failed to run: ${r.error.code ?? r.error.message}`,
    );
  }
  assert.equal(r.signal, null, `${label} was killed by ${r.signal}`);
  return r;
}

test('ratchet CLI reports OK on the real tree, also when invoked through a symlink', () => {
  const cli = join(import.meta.dirname, 'check-primordials.mjs');
  const { perKind, total } = totals(scanTree(ROOT).counts);
  const okLine = `OK: pollution ratchet holds (${total} sites: ${KINDS.map((k) => `${k} ${perKind[k]}`).join(', ')}).`;
  const dir = mkdtempSync(join(tmpdir(), 'primordials-cli-'));
  try {
    const link = join(dir, 'check-primordials.mjs');
    symlinkSync(cli, link);
    for (const [how, path] of [
      ['direct path', cli],
      ['symlink', link],
    ]) {
      const r = run(`ratchet CLI (${how})`, process.execPath, [path]);
      assert.equal(r.status, 0, `ratchet CLI (${how}) exited ${r.status}: ${r.stderr}`);
      assert.match(
        r.stdout,
        /^OK: pollution ratchet holds/m,
        `ratchet CLI (${how}) did not print its OK line; stdout: ${JSON.stringify(r.stdout)}`,
      );
      assert.ok(
        r.stdout.split('\n').includes(okLine),
        `ratchet CLI (${how}) OK line does not report the in-process scan; want ${JSON.stringify(okLine)}, stdout: ${JSON.stringify(r.stdout)}`,
      );
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// The spawn above runs on the real tree, which is clean and whose fixtures pass, so
// no failing branch of the CLI is ever reached there: a CLI that skipped selfTest(),
// skipped compare(), or skipped the scan and echoed the baseline's own totals (equal
// to the scan on a passing tree, by definition) passed it. These drive those branches
// through the REAL CLI source rather than a root override on it: ROOT is derived from
// the CLI's own location (lib/primordials-detect.mjs), so a copy of the CLI, its lib/,
// the baseline and the scanned tree inside a scratch dir scans that copy. Copied at
// test time from the working tree, so a mutated check-primordials.mjs is what runs;
// node_modules is symlinked in so acorn resolves.
function ratchetSandbox() {
  const repo = join(import.meta.dirname, '..');
  // Without installed deps the symlink below dangles, the copied CLI dies resolving
  // acorn, and the tests fail on a missing "+1" line that says nothing about why.
  assert.ok(
    existsSync(join(repo, 'node_modules', 'acorn')),
    'sandbox needs installed deps: node_modules/acorn missing — run bun install',
  );
  const root = mkdtempSync(join(tmpdir(), 'primordials-sandbox-'));
  // The caller's finally only exists once this returns; a failed copy (EACCES,
  // ENOSPC) would otherwise leave the temp dir behind.
  try {
    for (const rel of [
      'scripts/check-primordials.mjs',
      'scripts/lib',
      'pkg/runtime/js',
      'tests/pollution-baseline.json',
    ]) {
      cpSync(join(repo, rel), join(root, rel), { recursive: true });
    }
    symlinkSync(join(repo, 'node_modules'), join(root, 'node_modules'));
  } catch (err) {
    rmSync(root, { recursive: true, force: true });
    throw err;
  }
  return { root, cli: join(root, 'scripts', 'check-primordials.mjs') };
}

// One pollutable method call added to a scanned module must fail the CLI and name the
// file. A CLI that echoes the baseline instead of scanning, or never runs compare(),
// exits 0 with its OK line here.
test('ratchet CLI fails and names the file when a scanned module gains a site', () => {
  const { root, cli } = ratchetSandbox();
  try {
    const key = 'internal/punycode.js';
    const base = JSON.parse(readFileSync(join(root, 'tests', 'pollution-baseline.json'), 'utf8'))[
      key
    ].method;
    appendFileSync(
      join(root, 'pkg', 'runtime', 'js', key),
      '\nfunction injectedRatchetSite(a) { return a.push(1); }\n',
    );
    const r = run('ratchet CLI (sandbox, +1 site)', process.execPath, [cli]);
    assert.doesNotMatch(
      r.stdout,
      /^OK: pollution ratchet holds/m,
      `ratchet CLI printed OK over a tree with a new site; stdout: ${JSON.stringify(r.stdout)}`,
    );
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} over a tree with a new site`);
    assert.ok(
      r.stderr.includes(`${key}: ${base + 1} method sites, baseline ${base} (+1):`),
      `ratchet CLI did not report ${key} +1 method; stderr: ${JSON.stringify(r.stderr)}`,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// A detector whose self-test fails must not report on the tree. The sandbox's
// fixtures are replaced by a stub with the same exports whose selfTest() fails; a CLI
// that skips selfTest() scans the clean copy and prints OK.
test('ratchet CLI refuses to report when its self-test fails', () => {
  const { root, cli } = ratchetSandbox();
  try {
    writeFileSync(
      join(root, 'scripts', 'lib', 'primordials-fixtures.mjs'),
      'export const E = () => ({});\nexport const WRAP = (s) => s;\nexport const SELF_TEST = [];\n' +
        "export function selfTest() { return ['injected detector failure']; }\n",
    );
    const r = run('ratchet CLI (sandbox, failing self-test)', process.execPath, [cli]);
    assert.doesNotMatch(
      r.stdout,
      /^OK: pollution ratchet holds/m,
      `ratchet CLI printed OK with a failing self-test; stdout: ${JSON.stringify(r.stdout)}`,
    );
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} with a failing self-test`);
    assert.match(
      r.stderr,
      /SELF-TEST FAILED/,
      `no SELF-TEST FAILED; stderr: ${JSON.stringify(r.stderr)}`,
    );
    assert.match(r.stderr, /injected detector failure/, 'self-test failure text not reported');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// The baseline-side refusals, each over the same sandbox with ONE change to the copied
// baseline or tree. On the real tree none of these branches is reached (it holds, and
// nothing runs --update), so a CLI with any of them disabled passed every test above.
// Each test asserts the exit and the refusal line; the mutant that skips the branch
// falls through to OK (or, for --update, to a silent rewrite) and exits 0.
const sandboxBaseline = (root) => join(root, 'tests', 'pollution-baseline.json');
const PUNYCODE = 'internal/punycode.js';

// `--update` over a tree that gained a site must refuse, and leave the baseline as it
// was: the ratchet only moves down, and UPDATE=1 is what a contributor reaches for when
// it fails. --allow-raise is the explicit way through.
test('ratchet CLI --update refuses to raise the baseline and leaves it untouched', () => {
  const { root, cli } = ratchetSandbox();
  try {
    const before = readFileSync(sandboxBaseline(root), 'utf8');
    const base = JSON.parse(before)[PUNYCODE].method;
    appendFileSync(
      join(root, 'pkg', 'runtime', 'js', PUNYCODE),
      '\nfunction injectedRatchetSite(a) { return a.push(1); }\n',
    );
    const r = run('ratchet CLI (sandbox, --update over a raise)', process.execPath, [
      cli,
      '--update',
    ]);
    assert.equal(r.status, 1, `ratchet CLI --update exited ${r.status} over a raise`);
    assert.match(
      r.stderr,
      /^Refusing to RAISE the baseline/m,
      `stderr: ${JSON.stringify(r.stderr)}`,
    );
    assert.ok(
      r.stderr.includes(`  ${PUNYCODE}: method ${base} -> ${base + 1} (+1)`),
      `the raise is not named; stderr: ${JSON.stringify(r.stderr)}`,
    );
    assert.equal(readFileSync(sandboxBaseline(root), 'utf8'), before, 'the baseline was rewritten');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// A baseline key whose file is gone is a ceiling waiting for the path to come back.
test('ratchet CLI fails on a baseline entry whose file no longer exists', () => {
  const { root, cli } = ratchetSandbox();
  try {
    const baseline = JSON.parse(readFileSync(sandboxBaseline(root), 'utf8'));
    baseline['internal/gone.js'] = baseline[PUNYCODE];
    writeFileSync(sandboxBaseline(root), JSON.stringify(baseline, null, 2) + '\n');
    const r = run('ratchet CLI (sandbox, stale entry)', process.execPath, [cli]);
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} over a stale baseline entry`);
    assert.match(r.stderr, /^Stale baseline entries/m, `stderr: ${JSON.stringify(r.stderr)}`);
    assert.match(r.stderr, /^ {2}internal\/gone\.js$/m, `stderr: ${JSON.stringify(r.stderr)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// A floor the tree has dropped below must be committed, or the slack lets the next
// site in for free: an improvement exits 1 and says how to record it.
test('ratchet CLI fails until an improvement is committed to the baseline', () => {
  const { root, cli } = ratchetSandbox();
  try {
    const baseline = JSON.parse(readFileSync(sandboxBaseline(root), 'utf8'));
    const base = baseline[PUNYCODE].method;
    baseline[PUNYCODE].method = base + 1;
    writeFileSync(sandboxBaseline(root), JSON.stringify(baseline, null, 2) + '\n');
    const r = run('ratchet CLI (sandbox, improvement)', process.execPath, [cli]);
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} over an uncommitted improvement`);
    assert.ok(
      r.stdout.includes(`${PUNYCODE}: method ${base} < baseline ${base + 1} — hardened by 1.`),
      `the improvement is not named; stdout: ${JSON.stringify(r.stdout)}`,
    );
    assert.match(r.stdout, /^Ratchet improved/m, `stdout: ${JSON.stringify(r.stdout)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// A missing or unreadable baseline must fail, never pass: deleting
// tests/pollution-baseline.json must not turn the pollution gate green. And a corrupt
// one is not a missing one — `--update` over it would rewrite every floor to whatever
// the tree is now, past the refuse-to-raise guard (the comment above `haveBaseline` in
// the CLI says how that shipped once).
test('ratchet CLI fails when the baseline is missing', () => {
  const { root, cli } = ratchetSandbox();
  try {
    rmSync(sandboxBaseline(root));
    const r = run('ratchet CLI (sandbox, no baseline)', process.execPath, [cli]);
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} with no baseline`);
    assert.match(r.stderr, /^No baseline at /m, `stderr: ${JSON.stringify(r.stderr)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

const CORRUPT = '{\n<<<<<<< ours\n  "internal/url.js": {}\n';

test('ratchet CLI fails on a baseline that is not valid JSON', () => {
  const { root, cli } = ratchetSandbox();
  try {
    writeFileSync(sandboxBaseline(root), CORRUPT);
    const r = run('ratchet CLI (sandbox, corrupt baseline)', process.execPath, [cli]);
    assert.equal(r.status, 1, `ratchet CLI exited ${r.status} over a corrupt baseline`);
    assert.match(r.stderr, /is not valid JSON/, `stderr: ${JSON.stringify(r.stderr)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('ratchet CLI --update refuses to rewrite a corrupt baseline', () => {
  const { root, cli } = ratchetSandbox();
  try {
    writeFileSync(sandboxBaseline(root), CORRUPT);
    const r = run('ratchet CLI (sandbox, --update over a corrupt baseline)', process.execPath, [
      cli,
      '--update',
    ]);
    assert.equal(
      readFileSync(sandboxBaseline(root), 'utf8'),
      CORRUPT,
      '--update rewrote a corrupt baseline',
    );
    assert.equal(r.status, 1, `ratchet CLI --update exited ${r.status} over a corrupt baseline`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// The CLI's wiring of the shape check: one bad count, refused in both modes, and
// --update leaves the file as it was. The value cases are in-process
// (check-primordials.baseline.test.mjs, baselineProblems); the scan gains a site here so
// a CLI that skipped the check would also show the class turned off: exit 0, OK.
test('ratchet CLI refuses a baseline count it cannot compare, with --update too', () => {
  const { root, cli } = ratchetSandbox();
  try {
    const baseline = JSON.parse(readFileSync(sandboxBaseline(root), 'utf8'));
    baseline[PUNYCODE].method = 'x';
    const bad = JSON.stringify(baseline, null, 2) + '\n';
    writeFileSync(sandboxBaseline(root), bad);
    appendFileSync(
      join(root, 'pkg', 'runtime', 'js', PUNYCODE),
      '\nfunction injectedRatchetSite(a) { return a.push(1); }\n',
    );
    for (const args of [[], ['--update']]) {
      const how = args.length ? '--update' : 'the check';
      const r = run(`ratchet CLI (sandbox, string count, ${how})`, process.execPath, [
        cli,
        ...args,
      ]);
      assert.equal(readFileSync(sandboxBaseline(root), 'utf8'), bad, `${how} rewrote the baseline`);
      assert.equal(r.status, 1, `ratchet CLI (${how}) exited ${r.status} over a string count`);
      assert.ok(
        r.stderr.includes(`${PUNYCODE}: method is "x"`),
        `${how} did not name the entry; stderr: ${JSON.stringify(r.stderr)}`,
      );
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// Only a baseline that does not exist is missing. One that exists and cannot be read
// used to read as missing too, which put --update outside the raise guard.
test('ratchet CLI --update refuses a baseline it cannot read', (t) => {
  if (process.getuid?.() === 0) return t.skip('root reads through a write-only file');
  const { root, cli } = ratchetSandbox();
  try {
    const before = readFileSync(sandboxBaseline(root), 'utf8');
    chmodSync(sandboxBaseline(root), 0o200);
    const r = run('ratchet CLI (sandbox, unreadable baseline)', process.execPath, [
      cli,
      '--update',
    ]);
    chmodSync(sandboxBaseline(root), 0o600);
    assert.equal(
      readFileSync(sandboxBaseline(root), 'utf8'),
      before,
      '--update rewrote an unreadable baseline',
    );
    assert.equal(
      r.status,
      1,
      `ratchet CLI --update exited ${r.status} over an unreadable baseline`,
    );
    assert.match(r.stderr, /cannot be read/, `stderr: ${JSON.stringify(r.stderr)}`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
