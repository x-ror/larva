import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { recordsFailure, suiteFailure } from './assert-case-counts.mjs';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const SCRIPT = join(ROOT, 'runtime/gates/assert-case-counts.mjs');
const MANIFEST = join(ROOT, 'runtime/gates/case-counts.json');

// A throwaway tree holding `files` (relative path → text), removed after the test.
function fixture(t, files) {
  const dir = mkdtempSync(join(tmpdir(), 'case-counts-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  for (const [rel, text] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, rel)), { recursive: true });
    writeFileSync(join(dir, rel), text);
  }
  return dir;
}

// The CLI's wiring, once: it reads the real manifest and the real tree. This is also
// the floor's only live caller — `make check-js` runs it, so a PR that deletes a bench
// file or a corpus record fails CI here. The record and bench floors are checked by
// nothing else (the oracle runners hold only their own case floors), so --all must be
// seen to reach them.
test('--all passes against current tree', () => {
  const r = spawnSync(process.execPath, [SCRIPT, '--all'], {
    cwd: ROOT,
    encoding: 'utf8',
  });
  assert.equal(r.status, 0, r.stderr || r.stdout);
  assert.match(r.stdout, /case-count ok/);
  assert.match(
    r.stdout,
    /record-count ok: tests\/dom\/html5lib\/chrome\.jsonl/,
    '--all did not check the corpus record floor',
  );
  assert.match(r.stdout, /bench-count ok/, '--all did not check the bench floor');
});

test('manifest floors are positive integers', () => {
  const m = JSON.parse(readFileSync(MANIFEST, 'utf8'));
  for (const [key, spec] of Object.entries(m.suites)) {
    assert.ok(Number.isInteger(spec.min) && spec.min > 0, key);
  }
  for (const [key, spec] of Object.entries(m.records ?? {})) {
    assert.ok(Number.isInteger(spec.min_records) && spec.min_records > 0, key);
  }
  assert.ok(m.bench.min_files >= 1);
});

// A real run below the floor, not a grep of the script's text (CLAUDE.md §6): the
// floor is what fails a suite whose cases were deleted.
test('a suite one case below its floor fails', (t) => {
  const dir = fixture(t, { 'cases/a.js': '', 'cases/b.js': '', 'cases/c.txt': '' });
  assert.equal(suiteFailure(dir, 'cases', { globs: ['*.js'], min: 2 }), null);
  assert.equal(
    suiteFailure(dir, 'cases', { globs: ['*.js'], min: 3 }),
    'gate-integrity case-count: cases has 2 cases, expected >= 3 (see runtime/gates/case-counts.json)',
    'a suite one case below its floor passed',
  );
});

test('a record file one record below its floor fails', (t) => {
  const dir = fixture(t, { 'r.jsonl': '{"chrome":"x"}\n{"name":"a"}\n{"name":"b"}\n' });
  assert.equal(recordsFailure(dir, 'r.jsonl', { min_records: 2, header: true }), null);
  assert.equal(
    recordsFailure(dir, 'r.jsonl', { min_records: 3, header: true }),
    'gate-integrity record-count: r.jsonl has 2 records, expected >= 3 (see runtime/gates/case-counts.json)',
    'a record file one record below its floor passed',
  );
});

test('a header line is not a record', (t) => {
  const dir = fixture(t, { 'r.jsonl': '{"chrome":"x"}\n{"name":"a"}\n' });
  assert.equal(recordsFailure(dir, 'r.jsonl', { min_records: 2 }), null);
  assert.match(
    recordsFailure(dir, 'r.jsonl', { min_records: 2, header: true }) ?? '',
    /has 1 records, expected >= 2/,
    'the header line counted as a record',
  );
});

// A truncated or hand-mangled line must not count toward the floor.
test('a line that is not a JSON object fails the record floor', (t) => {
  const dir = fixture(t, { 'r.jsonl': '{"name":"a"}\n{"name":\n{"name":"c"}\n' });
  assert.equal(
    recordsFailure(dir, 'r.jsonl', { min_records: 1 }),
    'gate-integrity record-count: r.jsonl:2 is not a JSON object (see runtime/gates/case-counts.json)',
    'a malformed record line was counted',
  );
  const blank = fixture(t, { 'r.jsonl': '{"name":"a"}\n\n{"name":"c"}\n' });
  assert.match(recordsFailure(blank, 'r.jsonl', { min_records: 1 }) ?? '', /r\.jsonl:2 is not/);
});

test('a missing record file fails', (t) => {
  const dir = fixture(t, {});
  assert.equal(
    recordsFailure(dir, 'r.jsonl', { min_records: 1 }),
    'gate-integrity record-count: r.jsonl does not exist (see runtime/gates/case-counts.json)',
  );
});
