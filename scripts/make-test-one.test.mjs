// `make test-one` is the single-test command implementers and auditors are handed, so a
// test it runs must be held to what its package's own target holds it to. For the
// packages in the Makefile's LEAK_CHECKED_PKGS that includes failing on a leak, which
// core/testing does only under -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true; without it,
// test-one printed "+++ leak 64.00KiB" and then "The test was successful", rc 0, and a
// by-hand mutation of a leak-pinned test read as a survivor.
//
// These drive the real recipes with ODIN=echo (test-one) and `make -n` (the package
// targets), so the odin commands come back as text and nothing is compiled; `-o
// native-deps` keeps the C deps from building. That the define then fails a leaking test
// is core/testing's behaviour, which the packages' own targets already rely on.
//
// LEAK_CHECKED is this file's own list, not one read from the Makefile: a list derived
// from the Makefile would follow a package dropped from it, and that drop is exactly
// what these tests are here to catch.

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const LEAK = '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true';
const LEAK_CHECKED = ['pkg/html', 'pkg/http', 'pkg/http/cookie', 'pkg/tls', 'pkg/http/proxy'];

function make(args) {
  const env = { ...process.env };
  // A parent make (make check-js) would hand its jobserver and level down.
  delete env.MAKEFLAGS;
  delete env.MAKELEVEL;
  delete env.MFLAGS;
  const r = spawnSync('make', ['-o', 'native-deps', ...args], { cwd: ROOT, env, encoding: 'utf8' });
  assert.equal(r.status, 0, `make ${args.join(' ')} exited ${r.status}: ${r.stderr}`);
  return r.stdout;
}

/** The odin argv `make test-one` would run, as `echo` printed it. */
function testOne(vars) {
  const lines = make(['-s', 'test-one', 'ODIN=echo', ...vars])
    .trim()
    .split('\n');
  return lines[lines.length - 1];
}

test('a leak-checked package found from the test name gets the leak define', () => {
  const argv = testOne(['T=clienthello_matches_chrome_158']);
  assert.match(argv, /^test pkg\/tls /);
  assert.ok(argv.includes(LEAK), `no ${LEAK} in: ${argv}`);
});

test('every leak-checked package named by PKG gets it, trailing slash or not', () => {
  for (const pkg of [...LEAK_CHECKED, 'pkg/html/']) {
    const argv = testOne(['T=x', `PKG=${pkg}`]);
    assert.ok(argv.includes(LEAK), `PKG=${pkg}: no ${LEAK} in: ${argv}`);
  }
});

test('the package targets build exactly the leak-checked packages, each with the define', () => {
  const lines = make(['-n', 'test-html-odin', 'test-http-odin', 'ODIN=odin'])
    .split('\n')
    .filter((l) => l.startsWith('odin test '));
  const built = lines.map((l) => l.split(' ')[2]);
  assert.deepEqual([...built].sort(), [...LEAK_CHECKED].sort());
  for (const l of lines) assert.ok(l.includes(LEAK), `no ${LEAK} in: ${l}`);
});

test('a package outside the list does not', () => {
  const argv = testOne(['T=x', 'PKG=pkg/runtime/eventloop']);
  assert.match(argv, /^test pkg\/runtime\/eventloop /);
  assert.ok(!argv.includes(LEAK), `unexpected ${LEAK} in: ${argv}`);
});
