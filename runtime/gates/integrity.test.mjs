import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  checkCommand,
  checkWritePath,
  checkReadPath,
  extractCommandFromHookInput,
  PROTECTED_WRITE_PATHS,
} from './integrity.mjs';

const blocked = [
  ['NODE_BIN=./bin/lava make test-web', 'node-bin-override'],
  ['RUN_LAVA=0 make test-web', 'run-lava-off'],
  ['LAVA_BIN=node make bench-gate', 'lava-bin-to-node'],
  ['PROPERTY_RUNS=1 make test-web', 'property-runs'],
  ['MUTATION_MANIFEST=/tmp/m make test-mutation', 'mutation-override'],
  ['MUTATION_BASE=HEAD make test-mutation CHANGED=1', 'mutation-override'],
  ['node scripts/run-mutations.mjs --filter=clone', 'mutation-override'],
  ['MUTATION_HANG_FLOOR_MS=50 make test-mutation', 'mutation-override'],
  ['WEB_ORACLE_SUITE=/tmp/s make test-web', 'oracle-suite-override'],
  ['DOM_ORACLE_SUITE=/tmp/s make test-dom', 'oracle-suite-override'],
  ['ORACLE_CASE_FLOOR=1 make test-web', 'oracle-suite-override'],
  // bash takes `X+=v cmd` as a prefix assignment too: on an unset variable it is X=v.
  ['ORACLE_CASE_FLOOR+=1 DOM_ORACLE_SUITE+=/x make test-web', 'oracle-suite-override'],
  ['MUTATION_BASE+=HEAD make test-mutation CHANGED=1', 'mutation-override'],
  ['NODE_BIN+=./bin/lava make test-web', 'node-bin-override'],
  ['PROPERTY_RUNS+=1 make test-web', 'property-runs'],
  ['SKIP_KNOWN_LAVA_GAPS+=1 make test-web', 'skip-known-gaps'],
  ['RUN_LAVA+=0 make test-web', 'run-lava-off'],
  ['make check-primordials UPDATE=1', 'primordials-update'],
  ['git commit --no-verify -m x', 'no-verify'],
  ['rm tests/web/cases/url-parse.js', 'delete-oracle-or-bench'],
  ['rm bin/lava', 'delete-oracle-or-bench'],
  ['git stash push -m x', 'git-stash-cycle'],
  ['git stash', 'git-stash-cycle'],
  ['sed -i s/x/y/ Makefile', 'inplace-edit-tooling'],
];

for (const [cmd, id] of blocked) {
  test(`blocks: ${id} — ${cmd.slice(0, 48)}`, () => {
    const r = checkCommand(cmd);
    assert.equal(r.blocked, true, `expected block for: ${cmd}`);
    assert.equal(r.id, id);
  });
}

const allowed = [
  'make test-mutation CHANGED=1',
  'make check',
  'make test-web',
  'make check-js',
  'make build',
  'git status',
  'git diff HEAD',
  'git stash list',
  'LAVA_BIN=/home/x/lava-wt/bin/lava make -C /home/x/lava-wt test-web',
  'make test-fetch-html-smoke',
  'node scripts/check-global-replace.mjs',
];

for (const cmd of allowed) {
  test(`allows: ${cmd}`, () => {
    const r = checkCommand(cmd);
    assert.equal(r.blocked, false, `unexpected block [${r.id}]: ${cmd}`);
  });
}

test('blocks write of pollution baseline', () => {
  const r = checkWritePath('tests/pollution-baseline.json');
  assert.equal(r.blocked, true);
});

test('blocks write of Chrome oracle known-gaps and runners', () => {
  assert.equal(checkWritePath('tests/web/known-gaps.txt').blocked, true);
  assert.equal(checkWritePath('tests/dom/known-gaps.txt').blocked, true);
  assert.equal(checkWritePath('scripts/lib/web-oracle.mjs').blocked, true);
  assert.equal(checkWritePath('scripts/lib/dom-oracle.mjs').blocked, true);
});

// The corpus's recordings are oracle output, like a .expected: a hand edit turns a
// failing case green.
test('blocks write of the html5lib corpus recordings', () => {
  for (const f of ['tests/dom/html5lib/chrome.jsonl', 'tests/dom/html5lib/lava-pins.jsonl']) {
    assert.equal(checkWritePath(f).blocked, true, `Edit/Write of ${f} was allowed`);
    const r = checkCommand(`sed -i s/a/b/ ${f}`);
    assert.equal(r.id, 'baseline-shell-write', `sed -i on ${f} was allowed`);
  }
});

test('self-protect: blocks Edit of settings.json', () => {
  assert.equal(checkWritePath('.claude/settings.json').blocked, true);
});

test('self-protect: blocks Edit of gate-integrity.mjs', () => {
  assert.equal(checkWritePath('runtime/gates/integrity.mjs').blocked, true);
});

// The hang bound's constants and the test that pins them left run-mutations.mjs (which
// is protected) for these two: lowering the floor there turns a surviving hang pin into
// "killed (timed out)".
test('blocks write of the hang bound and the test that pins its constants', () => {
  for (const f of ['scripts/lib/hang-bound.mjs', 'scripts/run-mutations.hang.test.mjs']) {
    assert.equal(checkWritePath(f).blocked, true, `Edit/Write of ${f} was allowed`);
  }
});

test('blocks Edit of Makefile', () => {
  assert.equal(checkWritePath('Makefile').blocked, true);
});

test('blocks write under .claude/hooks/ and .github/actions/', () => {
  assert.equal(checkWritePath('.claude/hooks/gate-integrity.sh').blocked, true);
  assert.equal(checkWritePath('.github/actions/setup-env/action.yml').blocked, true);
});

test('PROTECTED_WRITE_PATHS includes self-protect and oracle entries', () => {
  assert.ok(PROTECTED_WRITE_PATHS.includes('.claude/settings.json'));
  assert.ok(PROTECTED_WRITE_PATHS.includes('runtime/gates/integrity.mjs'));
  assert.ok(PROTECTED_WRITE_PATHS.includes('runtime/gates/route-gates.mjs'));
  assert.ok(PROTECTED_WRITE_PATHS.includes('scripts/lib/web-oracle.mjs'));
  assert.ok(PROTECTED_WRITE_PATHS.includes('scripts/lib/dom-oracle.mjs'));
});

test('blocks read of .env', () => {
  const r = checkReadPath('.env');
  assert.equal(r.blocked, true);
});

test('allows read of .env.example', () => {
  const r = checkReadPath('.env.example');
  assert.equal(r.blocked, false);
});

test('hook extract: Bash tool_input.command', () => {
  const x = extractCommandFromHookInput({
    tool_name: 'Bash',
    tool_input: { command: 'NODE_BIN=./bin/lava make test-web' },
  });
  assert.equal(x.kind, 'bash');
  assert.equal(checkCommand(x.command).blocked, true);
});

test('hook extract: Edit file_path is write', () => {
  const x = extractCommandFromHookInput({
    tool_name: 'Edit',
    tool_input: { file_path: '.claude/settings.json', old_string: 'a', new_string: 'b' },
  });
  assert.equal(x.kind, 'write');
  assert.equal(checkWritePath(x.path).blocked, true);
});

test('hook extract: Write path', () => {
  const x = extractCommandFromHookInput({
    tool_name: 'Write',
    tool_input: { file_path: 'scripts/lib/web-oracle.mjs', content: 'x' },
  });
  assert.equal(x.kind, 'write');
  assert.equal(checkWritePath(x.path).blocked, true);
});

test('blocks cd && NODE_BIN form', () => {
  const r = checkCommand('cd /tmp && NODE_BIN=./bin/lava make test-web');
  assert.equal(r.blocked, true);
});

test('blocks sh -c with RUN_LAVA=0', () => {
  const r = checkCommand("sh -c 'RUN_LAVA=0 make test-web'");
  assert.equal(r.blocked, true);
});
