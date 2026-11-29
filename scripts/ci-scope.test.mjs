// Tests for scripts/ci-scope.mjs. A wrong answer here skips gates on a pull
// request, so every case below is about narrowing too far, not too little.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { classify } from './ci-scope.mjs';

const SCRIPT = join(dirname(fileURLToPath(import.meta.url)), 'ci-scope.mjs');

test('prose only is docs', () => {
  assert.equal(classify(['README.md', 'docs/ARCHITECTURE.md', 'NOTICE']), 'docs');
});

test('agent and gate tooling is tooling', () => {
  assert.equal(
    classify([
      'agents/prompts/pr-gate.md',
      'runtime/gates/route-gates.mjs',
      'scripts/run-mutations.mjs',
    ]),
    'tooling',
  );
});

test('one runtime file among docs makes the whole PR code', () => {
  assert.equal(classify(['README.md', 'pkg/runtime/net.odin']), 'code');
});

test('a shell script under scripts/ is code, not tooling', () => {
  // build.sh and the oracle/smoke runners decide what the code gates see.
  assert.equal(classify(['scripts/build.sh']), 'code', 'scripts/build.sh did not classify as code');
  assert.equal(classify(['scripts/run-tests.sh']), 'code');
});

test("the web oracle's runner and print shim are code, its recorder tooling", () => {
  // They decide what `make test-web` compares; the recorder only writes recordings.
  assert.equal(classify(['scripts/run-web-oracle.mjs']), 'code');
  assert.equal(classify(['scripts/lib/web-oracle.mjs']), 'code');
  assert.equal(classify(['scripts/record-chrome.mjs']), 'tooling');
  assert.equal(classify(['tests/web/cases/url-parse.js']), 'code');
});

test("the DOM oracle's runner and tree walker are code, its recorder tooling", () => {
  // They decide what `make test-dom` compares; the recorder only writes recordings.
  assert.equal(classify(['scripts/run-dom-oracle.mjs']), 'code');
  assert.equal(classify(['scripts/lib/dom-oracle.mjs']), 'code');
  assert.equal(classify(['scripts/record-dom.mjs']), 'tooling');
  assert.equal(classify(['tests/dom/cases/void-elements.html']), 'code');
  // The runner imports the corpus library to hold corpus gap lines to recorded views;
  // the generator and the recorder are CLIs no code gate runs.
  assert.equal(
    classify(['scripts/lib/html5lib-corpus.mjs']),
    'code',
    'the corpus library the DOM runner imports classified as tooling',
  );
  assert.equal(classify(['scripts/gen-html5lib-cases.mjs']), 'tooling');
});

test('the process smokes and their shared helper are code', () => {
  // CI runs the smokes only for code: a tooling scope would let a change to one, or to
  // the helper all of them import, through without running a single smoke.
  for (const p of [
    'scripts/lib/smoke.mjs',
    'scripts/run-fetch-html-smoke.mjs',
    'scripts/run-page-fetch-h2-smoke.mjs',
    'scripts/run-serve-smoke.mjs',
  ]) {
    assert.equal(classify([p]), 'code', `${p} classified as tooling: no smoke would run`);
  }
});

test('the scripts behind the Format step and the serial lane are code', () => {
  // Each is run by one CI step that only code and full scopes reach (`make fmt` in
  // Format, `make test-odin-serial` in the test job): as tooling, a PR changing only
  // the script would never run it.
  for (const p of ['scripts/fmt-if.mjs', 'scripts/run-odin-serial.mjs']) {
    assert.equal(classify([p]), 'code', `${p} classified as tooling: the step using it is skipped`);
  }
});

test('agent prompts are tooling, not docs', () => {
  // scripts/agents-mirror.test.mjs, the only check that agents/specialists and its
  // .claude/agents copy agree and carry the reply contract, runs in check-js, which a
  // docs scope skips.
  for (const p of [
    'agents/specialists/gate-runner.md',
    '.claude/agents/gate-runner.md',
    'agents/prompts/conductor-reference/report-contract.md',
  ]) {
    assert.equal(classify([p]), 'tooling', `${p} classified as docs: the mirror test is skipped`);
  }
  assert.equal(classify(['README.md', 'agents/specialists/gate-runner.md']), 'tooling');
});

test('the Makefile and the workflows are code', () => {
  assert.equal(classify(['Makefile']), 'code');
  assert.equal(classify(['.github/workflows/ci.yml']), 'code');
});

test('the mutation manifest and tests are code', () => {
  assert.equal(classify(['tests/mutation-manifest.json']), 'code');
  assert.equal(classify(['tests/stdio/stdio-write.test.mjs']), 'code');
});

test('no paths is code, never a skip', () => {
  assert.equal(classify([]), 'code', 'an empty change list did not classify as code');
});

test('without a base the CLI reports full', () => {
  const r = spawnSync(process.execPath, [SCRIPT], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout.trim(), 'scope=full');
});

test('--paths drives the same classifier from the CLI', () => {
  const r = spawnSync(process.execPath, [SCRIPT, '--paths', 'docs/x.md', 'cmd/lava/main.odin'], {
    encoding: 'utf8',
  });
  assert.equal(r.stdout.trim(), 'scope=code');
});
