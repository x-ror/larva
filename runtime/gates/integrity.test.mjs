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
  // A case per rule that no other rule catches: with only the `+=` forms above,
  // deleting baseline-git-restore or cd-env-bypass left every test green.
  ['SKIP_KNOWN_LAVA_GAPS=1 make test-web', 'skip-known-gaps'],
  ['git checkout tests/web/known-gaps.txt', 'baseline-git-restore'],
  // RUN_LAVA=1 is not run-lava-off's 0, so only cd-env-bypass sees it.
  ['env RUN_LAVA=1 make test-web', 'cd-env-bypass'],
];

for (const [cmd, id] of blocked) {
  test(`blocks: ${id} — ${cmd.slice(0, 48)}`, () => {
    const r = checkCommand(cmd);
    assert.equal(r.blocked, true, `expected block for: ${cmd}`);
    assert.equal(r.id, id, `${cmd} was caught by ${r.id}, not ${id}`);
  });
}

// Every name whose assignment is blocked whatever the value, against every way of
// assigning it that a text filter can still read. The rules used to match `NAME=` as
// text, so a quoted or spliced name, or an assignment that never writes `NAME=`
// (`read`, `printf -v`, `export NAME` after either), passed for every one of them.
// The value is RUN_LAVA's 0 where it matters and arbitrary otherwise.
const PROTECTED_NAMES = [
  'NODE_BIN',
  'RUN_LAVA',
  'SKIP_KNOWN_LAVA_GAPS',
  'PROPERTY_RUNS',
  'MUTATION_MANIFEST',
  'MUTATION_ROOT',
  'MUTATION_BASE',
  'MUTATION_HANG_FLOOR_MS',
  'FILTER',
  'WEB_ORACLE_SUITE',
  'DOM_ORACLE_SUITE',
  'ORACLE_CASE_FLOOR',
];
const half = (n) => [n.slice(0, n.length >> 1), n.slice(n.length >> 1)];
const ASSIGNMENT_FORMS = {
  'env "NAME"=v': (n) => `env "${n}"=0 make test-web`,
  "env 'NAME'=v": (n) => `env '${n}'=0 make test-web`,
  'env NA""ME=v': (n) => `env ${half(n).join('""')}=0 make test-web`,
  "env NA''ME=v": (n) => `env ${half(n).join("''")}=0 make test-web`,
  'env NA\\ME=v': (n) => `env ${half(n).join('\\')}=0 make test-web`,
  'env NAME\\=v': (n) => `env ${n}\\=0 make test-web`,
  'read NAME <<< v; export NAME': (n) => `read -r ${n} <<< 0; export ${n}; make test-web`,
  'read NAME; export NAME': (n) => `read -r ${n}; export ${n}; make test-web`,
  'export NAME': (n) => `export ${n}; make test-web`,
  'printf -v NAME': (n) => `printf -v ${n} %s 0; export ${n}; make test-web`,
  'printf -vNAME': (n) => `printf -v${n} %s 0; make test-web`,
  'declare -x NAME': (n) => `declare -x ${n}; make test-web`,
  'typeset -x NAME': (n) => `typeset -x ${n}; make test-web`,
  'local NAME': (n) => `f() { local ${n}; make test-web; }; f`,
  'declare -n r=NAME': (n) => `declare -n r=${n}; r=0; make test-web`,
  'mapfile NAME': (n) => `mapfile -t ${n} < f; make test-web`,
  ': ${NAME:=v}': (n) => `: \${${n}:=0}; make test-web`,
  'NAME[0]=v': (n) => `${n}[0]=0; make test-web`,
  'for NAME in v': (n) => `for ${n} in 0; do make test-web; done`,
  'eval "NA""ME=v"': (n) => `eval "${half(n).join('""')}=0 make test-web"`,
  'process.env["NAME"]=v': (n) => `node -e 'process.env["${n}"]="0"; require("x")'`,
  'line continuation': (n) => `${half(n).join('\\\n')}=0 make test-web`,
  "bash -c 'read NAME <<< v && …'": (n) => `bash -c 'read -r ${n} <<< 0 && make test-web'`,
  'if …; then export NAME': (n) => `if true; then export ${n}; fi; make test-web`,
};

for (const [form, make] of Object.entries(ASSIGNMENT_FORMS)) {
  test(`blocks the assignment form ${form} for every protected name`, () => {
    const passed = PROTECTED_NAMES.filter((n) => !checkCommand(make(n)).blocked);
    assert.deepEqual(passed, [], `${form} passed the filter for: ${passed.join(', ')}`);
  });
}

// The normalisation must not turn ordinary shell into a block.
const allowedShell = [
  'export PATH=$PATH:/x/bin',
  'read -r line < f',
  'printf -v out %s x',
  'declare -a items',
  'export FOO=$NODE_BIN',
  'echo "$NODE_BIN"',
  "git commit -m \"it's fine\"",
  'for f in a b; do echo $f; done',
  // A builtin's name inside an argument is a word, not a command. (Quotes are gone by
  // then, so a `;` inside the message would still start one: a known false positive.)
  'git commit -m "export the NODE_BIN fix, read FILTER from argv"',
];
for (const cmd of allowedShell) {
  test(`allows ordinary shell: ${cmd}`, () => {
    const r = checkCommand(cmd);
    assert.equal(r.blocked, false, `unexpected block [${r.id}]: ${cmd}`);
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
  assert.equal(checkWritePath('.claude/settings.json').blocked, true, 'Edit of .claude/settings.json was allowed');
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
