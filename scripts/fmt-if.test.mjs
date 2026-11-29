// scripts/fmt-if.mjs: the two layout rules of CLAUDE.md §4 that no formatter applies.
//
// CI enforces them as `make fmt && git diff --exit-code`, which on a clean tree cannot
// tell a working formatter from one that does nothing: both leave no diff. So this
// runs the script on inputs that break each rule and holds the output to the rule.
//
// One subprocess test, as for every CLI here (CLAUDE.md §6): the script is a plain
// script with no exports and no entry-point guard, and its formatter is not changed
// to make it importable. The run covers each rule once, the cases each rule leaves
// alone, and then a second run that must change nothing (idempotence; `make fmt` runs
// it over the whole tree on every call).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const SCRIPT = join(import.meta.dirname, 'fmt-if.mjs');
const lines = (...l) => l.join('\n') + '\n';

// [file, rule the expectation shows, input, expected output]
const CASES = [
  [
    'blank.c',
    'blank lines around an if (C)',
    lines(
      'int f(int x) {',
      '\tint a = 1;',
      '\tif (x > a) {',
      '\t\ta = 2;',
      '\t}',
      '\tif (a) a++;',
      '\treturn a;',
      '}',
    ),
    // A braced if and a braceless one each get a blank line on both sides; the first
    // statement of the body stays put.
    lines(
      'int f(int x) {',
      '\tint a = 1;',
      '',
      '\tif (x > a) {',
      '\t\ta = 2;',
      '\t}',
      '',
      '\tif (a) a++;',
      '',
      '\treturn a;',
      '}',
    ),
  ],
  [
    'blank.odin',
    'blank lines around an if (Odin)',
    lines(
      'package p',
      '',
      'f :: proc(x: int) {',
      '\ta := 1',
      '\t// why the if is here',
      '\tif x > a {',
      '\t\ta = 2',
      '\t} else {',
      '\t\ta = 3',
      '\t}',
      '\tb := a',
      '\tif b do c()',
      '\td := b',
      '}',
      '',
      'g :: proc(x: int) {',
      '\tif x > 0 {',
      '\t\th()',
      '\t}',
      '}',
      '',
      'k :: proc(x: int) {',
      '\tswitch x {',
      '\tcase 1:',
      '\t\tif x > 0 {',
      '\t\t\th()',
      '\t\t}',
      '\tcase 2:',
      '\t}',
      '\ts := `',
      'if not code {',
      '`',
      '\tif x > 0 {',
      '\t\th()',
      '\t}',
      '',
      '\treturn',
      '}',
    ),
    // f: the blank line goes above the comment that belongs to the if, and after the
    // whole if/else chain; a `do` form that odinfmt left is one statement. g: an if that
    // opens and closes its block gets none. k: none after `case 1:` or before
    // `case 2:`, none inside a raw string, and no second blank line where one exists.
    lines(
      'package p',
      '',
      'f :: proc(x: int) {',
      '\ta := 1',
      '',
      '\t// why the if is here',
      '\tif x > a {',
      '\t\ta = 2',
      '\t} else {',
      '\t\ta = 3',
      '\t}',
      '',
      '\tb := a',
      '',
      '\tif b do c()',
      '',
      '\td := b',
      '}',
      '',
      'g :: proc(x: int) {',
      '\tif x > 0 {',
      '\t\th()',
      '\t}',
      '}',
      '',
      'k :: proc(x: int) {',
      '\tswitch x {',
      '\tcase 1:',
      '\t\tif x > 0 {',
      '\t\t\th()',
      '\t\t}',
      '\tcase 2:',
      '\t}',
      '\ts := `',
      'if not code {',
      '`',
      '',
      '\tif x > 0 {',
      '\t\th()',
      '\t}',
      '',
      '\treturn',
      '}',
    ),
  ],
  [
    'spread.odin',
    'one-line block spread over lines',
    lines(
      'package p',
      '',
      'f :: proc(x: int) -> int {',
      '\tif x > 1 {return 2}',
      '\treturn 0',
      '}',
      '',
      'g :: proc(x: int) {',
      '\tfor x > 0 {}',
      '\tif x == 0 {a(); b()}',
      '}',
    ),
    // One statement in the braces is spread; an empty `for {}` and a body of several
    // statements are left on their line.
    lines(
      'package p',
      '',
      'f :: proc(x: int) -> int {',
      '\tif x > 1 {',
      '\t\treturn 2',
      '\t}',
      '',
      '\treturn 0',
      '}',
      '',
      'g :: proc(x: int) {',
      '\tfor x > 0 {}',
      '',
      '\tif x == 0 {a(); b()}',
      '}',
    ),
  ],
];

function fmtIf(dir) {
  const r = spawnSync(process.execPath, [SCRIPT, dir], {
    encoding: 'utf8',
    timeout: 60_000,
    killSignal: 'SIGKILL',
  });
  assert.equal(r.error, undefined, `fmt-if did not run: ${r.error?.code}`);
  assert.equal(r.status, 0, `fmt-if exited ${r.status}: ${r.stderr}`);
  return r.stdout;
}

test('fmt-if applies both layout rules, leaves their exceptions alone, and is idempotent', () => {
  const dir = mkdtempSync(join(tmpdir(), 'fmt-if-'));
  try {
    for (const [file, , input] of CASES) writeFileSync(join(dir, file), input);
    assert.equal(fmtIf(dir).trim(), `fmt-if: ${CASES.length} of ${CASES.length} files changed`);
    for (const [file, rule, , want] of CASES) {
      assert.equal(
        readFileSync(join(dir, file), 'utf8'),
        want,
        `${rule}: ${file} is not as the rule says`,
      );
    }
    assert.equal(
      fmtIf(dir).trim(),
      `fmt-if: 0 of ${CASES.length} files changed`,
      'a second run changed a file',
    );
    for (const [file, , , want] of CASES) {
      assert.equal(readFileSync(join(dir, file), 'utf8'), want, `the second run rewrote ${file}`);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
