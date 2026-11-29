// The detector's fixtures, as a node:test file so `make test-scripts` reports each shape
// by name rather than as one opaque self-test exit code.
//
// The three `regression:` fixtures are the shapes that shipped a false "closed
// tree-wide" claim in ROADMAP.md. They are the reason this gate exists, so they are
// asserted individually here.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { scanSource, ALLOWED, gateReport } from './lib/global-replace-detect.mjs';
import { FIXTURES, selfTest } from './lib/global-replace-fixtures.mjs';

test('every fixture matches its expected hit count', () => {
  assert.deepEqual(selfTest(), []);
});

for (const f of FIXTURES) {
  test(`fixture: ${f.name}`, () => {
    assert.equal(scanSource(f.src, f.name).length, f.expect);
  });
}

test('a regex bound to a variable is seen (the miss that shipped a false claim)', () => {
  const src = `var RE = /[\\\\"]/g;\nfunction f(s) { return s.replace(RE, 'x'); }`;
  const hits = scanSource(src, 'mime-shape');
  assert.equal(hits.length, 1);
  assert.equal(hits[0].via, 'binding');
});

test('a new RegExp(p, "g") binding is seen (the miss the second pass still had)', () => {
  const src = `var RE = new RegExp('a', 'g');\nfunction f(s) { return s.replace(RE, ''); }`;
  const hits = scanSource(src, 'ansi-shape');
  assert.equal(hits.length, 1);
  assert.equal(hits[0].via, 'binding');
});

test('a non-global regex is not a spin risk and is not counted', () => {
  assert.equal(scanSource(`s.replace(/x/, 'y');`, 'x').length, 0);
  assert.equal(scanSource(`var R = /x/;\ns.replace(R, 'y');`, 'x').length, 0);
});

test('every allowlisted site carries a reason and a stable key (not file:line)', () => {
  for (const [site, reason] of ALLOWED) {
    // #337: keys are file:binding (or file:how:what), never file:line — line numbers
    // move whenever anything is inserted above the site and teach false hang alarms.
    assert.match(site, /^[\w./-]+:[A-Za-z_$][\w$]*(?::.+)?$/, `${site} should be file:binding`);
    assert.doesNotMatch(site, /:\d+$/, `${site} must not be keyed by line number (#337)`);
    assert.ok(reason.length > 40, `${site} needs a real reason, got: ${reason}`);
  }
});

test('allowKey prefers binding name over line (#337)', async () => {
  const { allowKey } = await import('./lib/global-replace-detect.mjs');
  const key = allowKey({
    file: 'node/util.js',
    line: 9999,
    how: '.replace()',
    what: 'ansiRegex = /x/g',
    via: 'binding',
  });
  assert.equal(key, 'node/util.js:ansiRegex');
});

// The gate's three refusals, decided by gateReport so they are pinned in-process. Each
// test feeds one condition and nothing else: a report that skipped the check would
// fall through to the OK line and exit 0, which is what each assertion rejects.
const SITE = {
  file: 'internal/a.js',
  line: 3,
  how: '.replace()',
  what: 'RE = /x/g',
  via: 'binding',
};

test('gateReport refuses a failed self-test without scanning the tree', () => {
  let scanned = false;
  const r = gateReport({
    selfTestFailures: ['literal regex: expected 1 hit(s), got 0'],
    scan: () => {
      scanned = true;
      return [];
    },
    allowed: new Map(),
  });
  assert.equal(r.code, 1, `a failed self-test exited ${r.code}`);
  assert.match(r.err.join('\n'), /SELF-TEST FAILED/);
  assert.match(r.err.join('\n'), /^ {2}literal regex: expected 1 hit\(s\), got 0$/m);
  assert.equal(scanned, false, 'the tree was scanned behind a blind detector');
});

test('gateReport refuses a global-flag site that ALLOWED does not list', () => {
  const r = gateReport({ selfTestFailures: [], scan: () => [SITE], allowed: new Map() });
  assert.equal(r.code, 1, `an unallowed site exited ${r.code}`);
  assert.match(
    r.err.join('\n'),
    /^ {2}internal\/a\.js:3 {2}\.replace\(\) {2}RE = \/x\/g {2}\[binding\]$/m,
  );
});

test('gateReport refuses an ALLOWED entry that names no site', () => {
  const allowed = new Map([['internal/gone.js:RE', 'a reason long enough to be a reason']]);
  const r = gateReport({ selfTestFailures: [], scan: () => [], allowed });
  assert.equal(r.code, 1, `a stale allowlist entry exited ${r.code}`);
  assert.match(r.err.join('\n'), /^ALLOWED lists a site that no longer exists:/m);
  assert.match(r.err.join('\n'), /^ {2}internal\/gone\.js:RE$/m);
});

test('gateReport passes a site ALLOWED lists, and counts it', () => {
  const allowed = new Map([['internal/a.js:RE', 'a reason long enough to be a reason']]);
  const r = gateReport({ selfTestFailures: [], scan: () => [SITE], allowed });
  assert.deepEqual(r.err, []);
  assert.equal(r.code, 0);
  assert.match(r.out.join('\n'), /^OK: .*\(1 site\(s\), 1 allowed and recorded\)\.$/m);
});

// The CLI's wiring, once: the optional root reaches the scan and a refusal reaches the
// exit code. Under the real tree the gate is clean, so without a root nothing could
// show a CLI that printed OK over a site.
test('global-replace CLI fails on a tree with one unallowed site and names it', () => {
  const root = mkdtempSync(join(tmpdir(), 'global-replace-'));
  try {
    mkdirSync(join(root, 'pkg/runtime/js/internal'), { recursive: true });
    writeFileSync(
      join(root, 'pkg/runtime/js/internal/a.js'),
      `var RE = /x/g;\nfunction f(s) {\n  return s.replace(RE, '');\n}\n`,
    );
    const r = spawnSync(
      process.execPath,
      [join(import.meta.dirname, 'check-global-replace.mjs'), root],
      {
        encoding: 'utf8',
        timeout: 60_000,
        killSignal: 'SIGKILL',
      },
    );
    assert.equal(r.error, undefined, `the CLI did not run: ${r.error?.code}`);
    assert.doesNotMatch(r.stdout, /^OK:/m, `the CLI printed OK over a site: ${r.stdout}`);
    assert.equal(r.status, 1, `the CLI exited ${r.status}: ${r.stderr}`);
    assert.match(
      r.stderr,
      /^ {2}internal\/a\.js:3 {2}\.replace\(\) {2}RE = \/x\/g {2}\[binding\]$/m,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
