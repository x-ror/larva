// The mutation gate's own tests.
//
// `/pr-gate` graded the absence of this file P0, and the reason is worth keeping:
// invert `if (r.ok)`, delete the baseline loop, or turn STALE into a silent
// `continue`, and every gate in the repo stayed green. A gate whose entire value is
// its own honesty had nothing checking that honesty — the same defect class it
// exists to catch, in itself.
//
// Each case drives the real runner as a subprocess against a THROWAWAY tree
// (`--root=` / `--manifest=`), never the repo. The fixture "gate" is a node:test
// file inside that tree whose pass/fail is decided by the fixture source, so a case
// can make the gate green, red-for-the-right-reason, or red-for-the-wrong-reason on
// demand without building anything.
//
// Every case also asserts the fixture source is byte-identical afterwards. That is
// not belt-and-braces: the manifest's replacements are, by construction, the
// pre-fix vulnerable code, so a restore that silently fails leaves a reintroduced
// security bug in a working tree.

import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readFileSync,
  rmSync,
  symlinkSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  SOURCE,
  GATE,
  makeTree,
  run,
  runClean,
  entry,
  sourceOf,
  withTree,
  odinStub,
} from './lib/run-mutations-fixture.mjs';

// --report's rows, split into fields; [] when the file was never written.
const reportRows = (path) =>
  existsSync(path)
    ? readFileSync(path, 'utf8')
        .trimEnd()
        .split('\n')
        .map((l) => l.split('\t'))
    : [];

test('a mutation that kills its gate for the recorded reason passes', () => {
  withTree([entry()], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /killed/);
    assert.match(out, /1\/1 test\(s\) died as recorded/);
    assert.equal(status, 0);
    assert.equal(sourceOf(dir), SOURCE, 'source must be restored');
  });
});

test('a mutation the gate does not notice is reported SURVIVED, exit 1', () => {
  // The headline case: mutate only the comment, so the gate stays green. If the
  // runner reports this as killed it is not observing the gate at all.
  withTree(
    [
      entry({
        find: '// fixture module — MARKER',
        replace: '// fixture module — MUTATED COMMENT',
        why: 'a comment-only change cannot affect the gate',
      }),
    ],
    {},
    (dir) => {
      const report = join(dir, 'report.tsv');
      const { status, out } = run(dir, [`--report=${report}`]);
      assert.match(out, /SURVIVED/);
      assert.doesNotMatch(out, /died as recorded/);
      assert.equal(status, 1);
      assert.equal(sourceOf(dir), SOURCE);
      // The verdict a baseline is compared on: a row missing here reads as an entry
      // that never ran, not as one that survived.
      assert.equal(reportRows(report)[1]?.[3], 'SURVIVED', 'the report must record SURVIVED');
    },
  );
});

test('red for an UNRECORDED reason is WRONG REASON, not a kill', () => {
  // This is 82d8a0e's entire point. The mutation breaks OTHER, so the gate goes
  // red — but on the assertion the entry does not name. Reporting that as "killed"
  // is how a mis-escaped replacement once looked like it worked.
  withTree(
    [
      entry({
        find: "export const OTHER = 'untouched';",
        replace: "export const OTHER = 'BROKEN';",
        expect_detail: 'THE-RECORDED-REASON',
      }),
    ],
    {},
    (dir) => {
      const report = join(dir, 'report.tsv');
      const { status, out } = run(dir, [`--report=${report}`]);
      assert.match(out, /WRONG REASON/);
      assert.match(out, /AN-UNRELATED-REASON/, 'must show what it got instead');
      assert.doesNotMatch(out, /died as recorded/);
      assert.equal(status, 1);
      assert.equal(sourceOf(dir), SOURCE);
      assert.equal(
        reportRows(report)[1]?.[3],
        'WRONG REASON',
        'the report must record WRONG REASON',
      );
    },
  );
});

test('a find that no longer matches is STALE and fails — never a skip', () => {
  withTree([entry({ find: 'THIS TEXT DOES NOT EXIST' })], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /STALE/);
    assert.match(out, /does not appear/);
    assert.equal(status, 1);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('an ambiguous find fails rather than patching an arbitrary occurrence', () => {
  // The source must still satisfy the gate, or the run stops at the red baseline
  // and never reaches the ambiguity check — which is what the runner did on the
  // first version of this fixture, correctly.
  const dup =
    "// fixture module — MARKER\nexport const VALUE = 'expected';\nexport const OTHER = 'untouched';\nconst PAD = 'expected';\nexport const USED = PAD;\n";
  withTree([entry({ find: "'expected'", replace: "'y'" })], { source: dup }, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /ambiguous/);
    assert.equal(status, 1);
    assert.equal(sourceOf(dir), dup);
  });
});

test('a gate that is already red is refused, and nothing is patched', () => {
  // "It went red" proves nothing about a gate that was already failing.
  const brokenSrc = SOURCE.replace("'expected'", "'ALREADY-BROKEN'");
  withTree([entry()], { source: brokenSrc }, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /already failing before any mutation/);
    assert.equal(status, 1);
    assert.equal(sourceOf(dir), brokenSrc, 'must not patch after refusing');
  });
});

test('a dirty source is refused, since it could not be restored', () => {
  withTree([entry()], {}, (dir) => {
    writeFileSync(join(dir, 'fx', 'src.mjs'), SOURCE + '// uncommitted\n');
    const { status, out } = run(dir);
    assert.match(out, /uncommitted changes/);
    assert.equal(status, 1);
  });
});

// The next two cases were ONE case with a disjunction —
// `/escapes the repo root|git status failed/` — and a review proved that pinned
// neither guard: deleting the containment check alone left 16/16 green, and so did
// deleting the git-status check alone. Only removing both went red. They are split
// so each asserts its own message, with no alternation.
test('a source escaping the repo root is refused by the containment check', () => {
  // Containment runs before git is asked anything, so the verdict can only come
  // from the path check. The unique name keeps concurrent runs from racing on a
  // shared tmpdir entry. Manifest source and the file we create MUST agree —
  // otherwise the runner never sees the outside file and "untouched" asserts
  // nothing.
  const name = `escape-${process.pid}.mjs`;
  withTree([entry({ source: `sub/../../${name}` })], {}, (dir) => {
    const outside = join(dir, '..', name);
    writeFileSync(outside, 'outside\n');
    try {
      const { status, out } = run(dir);
      assert.equal(status, 1);
      assert.match(out, /escapes the repo root/);
      assert.doesNotMatch(out, /git status failed/, 'must fail on containment, not on git');
      assert.equal(readFileSync(outside, 'utf8'), 'outside\n');
    } finally {
      // In the finally, not after the assertions: a failing assertion used to leak
      // this file into the shared tmpdir, where two concurrent runs then raced on
      // a fixed name.
      rmSync(outside, { force: true });
    }
  });
});

test('a git status that FAILS is not read as clean', () => {
  // `git status --porcelain -- <path>` exits 128 with EMPTY stdout when the path is
  // outside the repo, so returning only stdout made a failure read as clean. Here
  // the tree is not a git repo at all, which makes git exit non-zero for a source
  // that is perfectly well contained.
  const dir = mkdtempSync(join(tmpdir(), 'lava-mut-nogit-'));
  try {
    mkdirSync(join(dir, 'fx'), { recursive: true });
    writeFileSync(join(dir, 'fx', 'src.mjs'), SOURCE);
    writeFileSync(join(dir, 'fx', 'gate.test.mjs'), GATE);
    writeFileSync(join(dir, 'manifest.json'), JSON.stringify({ mutations: [entry()] }, null, 2));
    const { status, out } = run(dir);
    assert.equal(status, 1);
    assert.match(out, /git status failed/);
    assert.doesNotMatch(out, /escapes the repo root/, 'must fail on git, not on containment');
    assert.equal(readFileSync(join(dir, 'fx', 'src.mjs'), 'utf8'), SOURCE, 'nothing patched');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a symlink pointing out of the repo is refused, not followed', () => {
  // The containment check is LEXICAL unless it resolves: `resolve()` does not follow
  // symlinks and `readFileSync`/`writeFileSync` do, so an in-repo link to an
  // out-of-root file passed the prefix test and the runner rewrote the target.
  // Reproduced by a review before realpathSync was added.
  withTree([entry({ source: 'fx/link.mjs' })], {}, (dir) => {
    const outside = join(dir, '..', `victim-${process.pid}.mjs`);
    writeFileSync(outside, 'DO-NOT-TOUCH\n');
    try {
      symlinkSync(outside, join(dir, 'fx', 'link.mjs'));
      const { status, out } = run(dir);
      assert.equal(status, 1);
      assert.match(out, /escapes the repo root/);
      assert.equal(readFileSync(outside, 'utf8'), 'DO-NOT-TOUCH\n', 'target must be untouched');
    } finally {
      rmSync(outside, { force: true });
    }
  });
});

test('a make: gate leaves the binary rebuilt from RESTORED source', () => {
  // needsBuild/dirtiesBinary had no coverage at all: every other fixture uses a
  // `node-test:` gate, so neither the compat-implies-build rule nor the
  // make-dirties-the-binary rule ever executed under test. The bug that split fixed
  // was security-relevant — a `--filter` over make: entries finished with a clean
  // git tree, a success message, and a bin/lava built from the mutated source.
  const dir = makeTree([
    {
      name: 'fixture dies when VALUE is broken',
      why: 'the make gate must observe VALUE through the built artifact',
      source: 'fx/src.mjs',
      find: "export const VALUE = 'expected';",
      replace: "export const VALUE = 'BROKEN';",
      gate: 'make:gate',
      expect_detail: 'make gate saw BROKEN',
    },
  ]);
  try {
    // `build` copies the source to the artifact; `gate` fails when the artifact
    // carries the mutation. Tabs matter to make.
    writeFileSync(
      join(dir, 'Makefile'),
      'build:\n\tmkdir -p bin && cp fx/src.mjs bin/lava\n\n' +
        'gate: build\n\t@grep -q BROKEN bin/lava && { echo "make gate saw BROKEN"; exit 1; } || exit 0\n',
    );
    const { status, out } = run(dir);
    assert.equal(status, 0, out);
    assert.match(out, /killed/);
    // The point of the case: the artifact on disk must be the RESTORED source, not
    // the mutated one the gate just built from.
    assert.equal(readFileSync(join(dir, 'bin', 'lava'), 'utf8'), SOURCE, 'binary must be rebuilt');
    assert.equal(sourceOf(dir), SOURCE);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// --- web:<case> / dom:<case> ----------------------------------------------------
//
// One oracle case instead of the whole suite: `make test-web` per entry was 71% of a
// full run (94 entries, 16.4 s each). The fixture stands in for the oracle runner at
// the path the gate spawns (scripts/run-<suite>-oracle.mjs) and for `make build`, so
// a case can see which cases the gate asked for and which binary it judged.
//
// The stand-in logs `<suite> <argv…>` per run, fails the case it was given when
// LAVA_BIN carries the mutation, and prints the runner's summary line. `ran` overrides
// the summary's pass count, for the zero-case refusal.
const fakeOracle = (suite, { ran } = {}) => `import { appendFileSync, readFileSync } from 'node:fs';
const names = process.argv.slice(2);
appendFileSync('bin/oracle.log', ${JSON.stringify(suite)} + ' ' + names.join(' ') + '\\n');
const broken = readFileSync(process.env.LAVA_BIN, 'utf8').includes('BROKEN');
if (broken) console.log('FAIL ' + names[0]);
console.log(${JSON.stringify(suite)} + ' oracle: ' + (${ran === undefined ? 'broken ? 0 : 1' : ran}) + ' pass, 0 known, ' + (broken ? 1 : 0) + ' fail');
process.exitCode = broken ? 1 : 0;
`;

function withOracleTree(suite, mutations, fn, oracle = fakeOracle(suite)) {
  const dir = makeTree(mutations);
  try {
    mkdirSync(join(dir, 'scripts'), { recursive: true });
    mkdirSync(join(dir, 'bin'), { recursive: true });
    writeFileSync(join(dir, 'scripts', `run-${suite}-oracle.mjs`), oracle);
    writeFileSync(join(dir, 'Makefile'), 'build:\n\t@mkdir -p bin && cp fx/src.mjs bin/lava\n');
    return fn(dir, { LAVA_BIN: join(dir, 'bin', 'lava') });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
// '' when the stand-in never ran, so that reads as the assertion's own message.
const oracleLog = (dir) => {
  const log = join(dir, 'bin', 'oracle.log');
  return existsSync(log) ? readFileSync(log, 'utf8') : '';
};

test('a web: gate runs the web oracle on its one case, against the mutant build', () => {
  withOracleTree(
    'web',
    [entry({ gate: 'web:the-case', expect_detail: 'FAIL the-case' })],
    (dir, env) => {
      const { status, out } = runClean(dir, [], env);
      // Baseline and mutant run, each asking for exactly the one case — never the
      // whole suite (no argument) and never more than the case.
      assert.equal(
        oracleLog(dir),
        'web the-case\nweb the-case\n',
        'the oracle must get the case alone',
      );
      // Killed BY the case: the stand-in fails only when the binary it judged was
      // built from the mutated source, so a gate that skipped the mutant build would
      // read SURVIVED here.
      assert.doesNotMatch(out, /SURVIVED/, 'the gate must judge the mutant build');
      assert.match(out, /killed \(FAIL the-case/);
      assert.equal(status, 0, out);
      // Like a make: gate, the mutant build is left on disk until the restore build.
      assert.equal(
        readFileSync(join(dir, 'bin', 'lava'), 'utf8'),
        SOURCE,
        'binary must be rebuilt',
      );
      assert.equal(sourceOf(dir), SOURCE);
    },
  );
});

test('a dom: gate runs the dom oracle on its one case', () => {
  withOracleTree(
    'dom',
    [entry({ gate: 'dom:a-case.page', expect_detail: 'FAIL a-case.page' })],
    (dir, env) => {
      const { status, out } = runClean(dir, [], env);
      assert.equal(oracleLog(dir), 'dom a-case.page\ndom a-case.page\n', 'the dom oracle must run');
      assert.match(out, /killed \(FAIL a-case\.page/);
      assert.equal(status, 0, out);
      assert.equal(sourceOf(dir), SOURCE);
    },
  );
});

test('a web: mutant that does not build is scored, and the run goes on', () => {
  // build() throws on a failed `make build`. Thrown inside the loop, one entry whose
  // replacement does not compile ended the run with no verdict, no report row, and
  // every later entry unrun — where its make:test-web form got a verdict from the red
  // make and the run continued. Scored like that make: gate: red, with the build's
  // own diagnosis as the detail, so the recorded reason decides KILLED or WRONG REASON.
  withOracleTree(
    'web',
    [
      entry({ name: 'does not compile', replace: "export const VALUE = 'NOCOMPILE';" }),
      entry({ name: 'compiles', expect_detail: 'FAIL the-case' }),
    ].map((e) => ({ ...e, gate: 'web:the-case' })),
    (dir, env) => {
      writeFileSync(
        join(dir, 'Makefile'),
        'build:\n\t@mkdir -p bin && if grep -q NOCOMPILE fx/src.mjs; then echo "Error: the mutant does not compile"; exit 1; fi; cp fx/src.mjs bin/lava\n',
      );
      const report = join(dir, 'report.tsv');
      const { status, out } = runClean(dir, [`--report=${report}`], env);
      assert.match(out, /\[2\/2\] compiles/, 'a build failure must not abort the run');
      const rows = reportRows(report);
      assert.deepEqual(rows[1]?.slice(1, 4), ['does not compile', 'web:the-case', 'WRONG REASON']);
      assert.match(
        rows[1][5],
        /the mutant does not compile/,
        'the build failure must be the detail',
      );
      assert.equal(rows[2]?.[3], 'killed');
      assert.equal(status, 1, out);
      assert.equal(
        readFileSync(join(dir, 'bin', 'lava'), 'utf8'),
        SOURCE,
        'binary must be rebuilt',
      );
      assert.equal(sourceOf(dir), SOURCE);
    },
  );
});

test('a web: gate judges the tree’s bin/lava, never an inherited LAVA_BIN', () => {
  // build() always writes <root>/bin/lava. `make test-web` set LAVA_BIN to that path
  // itself; a gate that passed the caller's LAVA_BIN on would judge a binary no mutant
  // was ever built into, and every web:/dom: entry would read SURVIVED.
  withOracleTree(
    'web',
    [entry({ gate: 'web:the-case', expect_detail: 'FAIL the-case' })],
    (dir) => {
      const decoy = join(dir, 'decoy-lava');
      writeFileSync(decoy, SOURCE);
      const { status, out } = runClean(dir, [], { LAVA_BIN: decoy });
      assert.doesNotMatch(
        out,
        /SURVIVED/,
        'the oracle must judge the tree’s bin/lava, not an inherited LAVA_BIN',
      );
      assert.equal(status, 0, out);
    },
  );
});

test('an oracle run that reports no case is a red baseline, not a pass', () => {
  // A selection that runs nothing exits 0 with "0 pass, 0 known, 0 fail". Read by
  // status alone that is a green baseline, and then SURVIVED for a mutation no case
  // ever observed — the node-test: "no such test" hole, in the oracle gates.
  withOracleTree(
    'web',
    [entry({ gate: 'web:the-case', expect_detail: 'FAIL the-case' })],
    (dir, env) => {
      const { status, out } = runClean(dir, [], env);
      assert.match(out, /ran no case/, 'a run of no case must not be a green baseline');
      assert.match(out, /already failing before any mutation/);
      assert.equal(status, 1, out);
      assert.doesNotMatch(out, /killed|SURVIVED/);
      assert.equal(sourceOf(dir), SOURCE);
    },
    fakeOracle('web', { ran: 0 }),
  );
});

test('a web: or dom: gate that names no case is refused', () => {
  // The oracle runners treat an empty argv as "every case", so an entry whose case
  // is missing would quietly widen back to the whole suite.
  for (const gate of ['web:', 'dom:']) {
    withTree([entry({ gate })], {}, (dir) => {
      const { status, out } = runClean(dir);
      assert.match(out, /names no case/, `${gate} with no case must be refused before it runs`);
      assert.equal(status, 1, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  }
});

test('--report writes one TSV row per entry with its verdict and seconds', () => {
  withTree([entry({ name: 'first' }), entry({ name: 'second', find: 'NOPE' })], {}, (dir) => {
    const path = join(dir, 'report.tsv');
    const { status, out } = runClean(dir, [`--report=${path}`]);
    assert.equal(status, 1, out);
    const rows = reportRows(path);
    assert.deepEqual(rows[0], ['index', 'name', 'gate', 'verdict', 'seconds', 'detail']);
    assert.equal(rows.length, 3, 'one row per entry');
    const [i1, n1, g1, v1, s1, d1] = rows[1];
    assert.deepEqual([i1, n1, g1, v1], ['1', 'first', 'node-test:fx/gate.test.mjs', 'killed']);
    assert.match(s1, /^\d+\.\d$/);
    assert.match(d1, /THE-RECORDED-REASON/);
    assert.deepEqual(rows[2].slice(0, 4), ['2', 'second', 'node-test:fx/gate.test.mjs', 'STALE']);
    assert.match(rows[2][5], /does not appear/);
  });
});

test('a replacement containing $-substitution patterns is written literally', () => {
  // With String.replace and a string pattern, `$&` and `$'` expand. A manifest
  // entry would then apply a patch nobody wrote, and "went red" would be reported
  // about it.
  const repl = 'export const VALUE = "$& and $\' and $1";';
  withTree([entry({ replace: repl, expect_detail: 'THE-RECORDED-REASON' })], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /killed/);
    assert.equal(status, 0);
    assert.equal(sourceOf(dir), SOURCE);
    assert.doesNotMatch(out, /\$& and/, 'the runner should not echo an expanded patch');
  });
});

test('an empty manifest fails rather than reading as a pass', () => {
  withTree([], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /no mutations/);
    assert.equal(status, 1);
  });
});

test('a --filter matching nothing fails rather than reporting 0/0 ok', () => {
  withTree([entry()], {}, (dir) => {
    const { status, out } = run(dir, ['--filter=nothing-matches-this']);
    assert.match(out, /no mutation matches/);
    assert.equal(status, 1);
  });
});

test('expect_detail is required, so an entry cannot silently opt out of it', () => {
  const e = entry();
  delete e.expect_detail;
  withTree([e], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /missing "expect_detail"/);
    assert.equal(status, 1);
  });
});

test('an explicit empty expect_detail is allowed — the opt-out must be visible', () => {
  withTree([entry({ expect_detail: '' })], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /killed/);
    assert.equal(status, 0);
  });
});

test('a deletion mutation (empty replace) is allowed and applied literally', () => {
  // Deleting a guard clause is the canonical mutation, so `replace: ''` must be a
  // valid entry rather than a validation error — it was rejected as "missing", and
  // the workaround was a fake non-empty replacement that no longer described the
  // break being tested.
  withTree(
    [entry({ find: "export const VALUE = 'expected';\n", replace: '', expect_detail: 'src.mjs' })],
    {},
    (dir) => {
      const { status, out } = run(dir);
      assert.doesNotMatch(out, /missing "replace"/);
      assert.match(out, /killed/);
      assert.equal(status, 0);
      assert.equal(sourceOf(dir), SOURCE);
    },
  );
});

test('expect_detail as an array accepts any alternative', () => {
  // Hang pins fail as timeout on some runners and RangeError on others; the
  // manifest records both with a string[]. Any one match is a kill.
  withTree(
    [
      entry({
        replace: "export const VALUE = 'broken';",
        expect_detail: ['NO-MATCH-A', 'THE-RECORDED-REASON', 'NO-MATCH-B'],
      }),
    ],
    {},
    (dir) => {
      const { status, out } = run(dir);
      assert.equal(status, 0, out);
      assert.match(out, /killed/);
    },
  );
});

test('expect_detail as an array rejects when none match', () => {
  withTree(
    [
      entry({
        replace: "export const VALUE = 'broken';",
        expect_detail: ['NO-MATCH-A', 'NO-MATCH-B'],
      }),
    ],
    {},
    (dir) => {
      const { status, out } = run(dir);
      assert.equal(status, 1, out);
      assert.match(out, /WRONG REASON/);
    },
  );
});

test('--list reports without patching anything', () => {
  withTree([entry()], {}, (dir) => {
    const { status, out } = run(dir, ['--list']);
    assert.equal(status, 0);
    assert.match(out, /fixture dies when VALUE is broken/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('--shard slices are disjoint, cover every entry, and keep a gate together', () => {
  // Three gate keys: the whole file, and two `test`-narrowed runs of it.
  const entries = [
    entry({ name: 'whole-a' }),
    entry({ name: 'whole-b' }),
    entry({ name: 'value-a', test: 'value is expected' }),
    entry({ name: 'other-a', test: 'other is untouched' }),
  ];
  withTree(entries, {}, (dir) => {
    const names = (shard) => {
      const { status, out } = run(dir, ['--list', `--shard=${shard}`]);
      assert.equal(status, 0, out);
      return entries.map((e) => e.name).filter((n) => out.includes(`  ${n}\n`));
    };
    const one = names('1/2');
    const two = names('2/2');
    assert.equal(one.filter((n) => two.includes(n)).length, 0, 'an entry ran in two shards');
    assert.deepEqual([...one, ...two].sort(), entries.map((e) => e.name).sort());
    // whole-a and whole-b share a gate, so one baseline: never split.
    assert.equal(one.includes('whole-a'), one.includes('whole-b'));
  });
});

test('a malformed --shard fails rather than running everything', () => {
  withTree([entry()], {}, (dir) => {
    for (const bad of ['3/2', '0/2', 'x']) {
      const { status, out } = run(dir, ['--list', `--shard=${bad}`]);
      assert.equal(status, 1, `--shard=${bad}: ${out}`);
      assert.match(out, /--shard must be i\/n/);
    }
  });
});

test('every mutation runs — one failure does not abort the rest', () => {
  withTree([entry({ name: 'first' }), entry({ name: 'second', find: 'NOPE' })], {}, (dir) => {
    const { status, out } = run(dir);
    assert.match(out, /\[1\/2\]/);
    assert.match(out, /\[2\/2\]/);
    assert.match(out, /STALE/);
    assert.equal(status, 1);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

// --- --changed ----------------------------------------------------------------
//
// Two sources, two gates, two entries. A second commit touches only the first
// source, so `--changed` against the first commit must run exactly one entry.
const OTHER_SOURCE = `export const SECOND = 'second';\n`;
const OTHER_GATE = `import test from 'node:test';
import assert from 'node:assert/strict';
import { SECOND } from './other.mjs';
test('second is second', () => {
  assert.equal(SECOND, 'second', 'THE-SECOND-REASON');
});
`;
const otherEntry = (over = {}) => ({
  name: 'second fixture dies when SECOND is broken',
  why: 'the second gate must observe SECOND',
  source: 'fx/other.mjs',
  find: "export const SECOND = 'second';",
  replace: "export const SECOND = 'BROKEN';",
  gate: 'node-test:fx/other.test.mjs',
  expect_detail: 'THE-SECOND-REASON',
  ...over,
});

function makeTwoSourceTree(mutations) {
  const dir = makeTree(mutations);
  const git = (...a) => execFileSync('git', a, { cwd: dir, stdio: 'pipe' });
  writeFileSync(join(dir, 'fx', 'other.mjs'), OTHER_SOURCE);
  writeFileSync(join(dir, 'fx', 'other.test.mjs'), OTHER_GATE);
  git('add', '-A');
  git('commit', '-qm', 'second source');
  const base = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: dir, encoding: 'utf8' }).trim();
  return { dir, git, base };
}

test('--changed runs only the entries whose source the diff touches', () => {
  const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    // Touch the first source without changing what its gate asserts on.
    writeFileSync(join(dir, 'fx', 'src.mjs'), SOURCE.replace('MARKER', 'MARKER edited'));
    git('commit', '-qam', 'touch first source');
    const { status, out } = runClean(dir, ['--changed'], { MUTATION_BASE: base });
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /fixture dies when VALUE is broken/);
    // The unaffected entry must not have run at all — not its baseline, not its kill.
    assert.doesNotMatch(out, /second fixture/);
    assert.doesNotMatch(out, /other\.test\.mjs/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed with nothing affected exits 0 and says it is not a full pass', () => {
  const { dir, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    const { status, out } = runClean(dir, ['--changed'], { MUTATION_BASE: base });
    assert.equal(status, 0, out);
    assert.match(out, /0 of 2 mutation\(s\) affected/);
    assert.match(out, /NOT a full pass/);
    // "ok: N/N died" is the full gate's sentence and must not appear for a no-op.
    assert.doesNotMatch(out, /mutation gate ok/);
    assert.equal(sourceOf(dir), SOURCE);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed keeps an entry that is new in the manifest even if its source is untouched', () => {
  const { dir, git, base } = makeTwoSourceTree([entry()]);
  try {
    writeFileSync(
      join(dir, 'manifest.json'),
      JSON.stringify({ mutations: [entry(), otherEntry()] }, null, 2),
    );
    git('commit', '-qam', 'record a second mutation');
    const { status, out } = runClean(dir, ['--changed'], { MUTATION_BASE: base });
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
    assert.match(out, /killed/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed keeps an entry whose gate file changed', () => {
  const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    writeFileSync(join(dir, 'fx', 'other.test.mjs'), OTHER_GATE + '// edited\n');
    git('commit', '-qam', 'edit the second gate');
    const { status, out } = runClean(dir, ['--changed'], { MUTATION_BASE: base });
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// The cases below pin the paths that WIDEN the selection — the ones that make
// `--changed` safe to route /pr-gate through. Each had no test, and a review
// removed each in turn with the suite staying green. They use `--list`, which is
// decided after selection and runs no gate, so they cost a git call and no more.
const listChanged = (dir, base) => runClean(dir, ['--changed', '--list'], { MUTATION_BASE: base });

test('--changed sees a renamed gate file under its OLD name', () => {
  // `git diff --name-only` follows renames and lists only the new path, so an entry
  // still naming the old one was never selected: "0 of 2 affected", exit 0, while
  // the full gate dies on a baseline that cannot find its file.
  const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    git('mv', 'fx/other.test.mjs', 'fx/renamed.test.mjs');
    git('commit', '-qm', 'rename the second gate');
    const { status, out } = listChanged(dir, base);
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed runs everything when the build machinery changed', () => {
  // A changed build script or runner means no entry's earlier verdict is evidence;
  // the promise route-gates and gates.md both make on --changed's behalf.
  const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    mkdirSync(join(dir, 'scripts'), { recursive: true });
    writeFileSync(join(dir, 'scripts', 'build.sh'), '#!/bin/sh\n');
    git('add', 'scripts/build.sh');
    git('commit', '-qm', 'touch the build script');
    const { status, out } = listChanged(dir, base);
    assert.equal(status, 0, out);
    assert.match(
      out,
      /scripts\/build\.sh changed — running all 2/,
      'a build-script change must select every entry',
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed: a Makefile change adds only the make: entries', () => {
  // A make: gate runs a Makefile recipe, so a Makefile edit can change its answer.
  // No other kind reads the Makefile beyond `make build`, whose recipe is one call
  // into scripts/build.sh — machinery in its own right — so a Makefile edit used to
  // re-run all ~540 entries for the ~75 it can reach.
  const { dir, git, base } = makeTwoSourceTree([
    entry(),
    otherEntry({ name: 'an oracle entry', gate: 'web:some-case' }),
    otherEntry({ name: 'a make entry', gate: 'make:gate' }),
  ]);
  try {
    writeFileSync(join(dir, 'Makefile'), 'build:\n\ttrue\n');
    git('add', 'Makefile');
    git('commit', '-qm', 'touch the Makefile');
    const { status, out } = listChanged(dir, base);
    assert.doesNotMatch(
      out,
      /an oracle entry|fixture dies when VALUE/,
      'a Makefile change must not select non-make: entries',
    );
    assert.match(out, /a make entry/, 'a Makefile change must select the make: entry');
    assert.match(out, /1 of 3 mutation\(s\) affected/);
    assert.equal(status, 0, out);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// An oracle entry's own files: its case and recording under cases/, and its pinned
// Lava output under known/ when it is a known gap. Written and committed after the
// base, so only the diff's paths decide.
function changeAfterBase(dir, git, files) {
  for (const f of files) {
    mkdirSync(join(dir, f, '..'), { recursive: true });
    writeFileSync(join(dir, f), 'changed\n');
  }
  git('add', '-A');
  git('commit', '-qm', 'change oracle files');
}

test('--changed keeps a web: entry when its own case changed, and no other', () => {
  const { dir, git, base } = makeTwoSourceTree([
    otherEntry({ name: 'case a entry', gate: 'web:a' }),
    otherEntry({ name: 'case b entry', gate: 'web:b' }),
  ]);
  try {
    changeAfterBase(dir, git, ['tests/web/cases/a.expected']);
    const { status, out } = listChanged(dir, base);
    assert.match(out, /case a entry/, 'a web: entry must be selected when its case changed');
    assert.doesNotMatch(out, /case b entry/, 'another case must not select it');
    assert.equal(status, 0, out);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed keeps a dom: entry when its view pin changed, matching the case exactly', () => {
  // A dom case is pinned per view, <case>.<view>.lava, and case names carry dots
  // themselves (x.page, x.frag-tr): x.page.tree.lava belongs to x.page, never to x.
  const { dir, git, base } = makeTwoSourceTree([
    otherEntry({ name: 'page case entry', gate: 'dom:x.page' }),
    otherEntry({ name: 'bare case entry', gate: 'dom:x' }),
  ]);
  try {
    changeAfterBase(dir, git, ['tests/dom/known/x.page.tree.lava']);
    const { status, out } = listChanged(dir, base);
    assert.match(out, /page case entry/, 'a dom: entry must be selected when its view pin changed');
    assert.doesNotMatch(
      out,
      /bare case entry/,
      'a case whose name is a prefix must not be selected',
    );
    assert.equal(status, 0, out);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("--changed keeps a dom: page case's entry when its sidecar script changed", () => {
  // A page case loads its external scripts from cases/<case>.<x>.js; they decide its
  // views as much as its HTML does. x.page.1.js belongs to x.page, never to x.
  const { dir, git, base } = makeTwoSourceTree([
    otherEntry({ name: 'page case entry', gate: 'dom:x.page' }),
    otherEntry({ name: 'bare case entry', gate: 'dom:x' }),
  ]);
  try {
    changeAfterBase(dir, git, ['tests/dom/cases/x.page.1.js']);
    const { status, out } = listChanged(dir, base);
    assert.match(
      out,
      /page case entry/,
      'a page case was not selected when its sidecar script changed',
    );
    assert.doesNotMatch(
      out,
      /bare case entry/,
      'a sidecar script selected a case whose name is a prefix',
    );
    assert.equal(status, 0, out);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("--changed keeps the html5lib corpus test's entries when the corpus data changed", () => {
  // pkg/html's corpus test reads the .dat inputs, Chrome's recordings, the Lava pins
  // and known-gaps.txt at run time: data, not *_test.odin, so the package rule alone
  // never sees them. Another test of the same package reads none of them.
  const CORPUS = 'odin:pkg/html:larva_html.html5lib_corpus_matches_chrome';
  const SELECTS = [
    // The DOM runner reads it too: a corpus gap line must name a recorded view.
    ['tests/dom/html5lib/chrome.jsonl', ['corpus', 'dom c']],
    ['scripts/lib/html5lib-corpus.mjs', ['dom c']],
    ['tests/dom/html5lib/lava-pins.jsonl', ['corpus']],
    ['tests/dom/html5lib/tests1.dat', ['corpus']],
    ['tests/dom/known-gaps.txt', ['corpus', 'dom c']],
    ['tests/dom/cases/c.html', ['dom c']],
  ];
  for (const [file, want] of SELECTS) {
    const { dir, git, base } = makeTwoSourceTree([
      otherEntry({ name: 'corpus', gate: CORPUS }),
      otherEntry({ name: 'html other', gate: 'odin:pkg/html:larva_html.other' }),
      otherEntry({ name: 'dom c', gate: 'dom:c' }),
    ]);
    try {
      changeAfterBase(dir, git, [file]);
      const { status, out } = listChanged(dir, base);
      const got = ['corpus', 'html other', 'dom c'].filter((n) => out.includes(`  ${n}\n`));
      assert.deepEqual(got, want, `${file} did not select exactly the entries that read it`);
      assert.equal(status, 0, out);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test('--changed keeps every entry of a suite whose runner, libs or known-gaps changed', () => {
  // These decide every case's verdict in their suite. The DOM runner imports
  // web-oracle.mjs as well (judge, parseKnown), so that lib selects both suites.
  const SELECTS = [
    ['scripts/run-web-oracle.mjs', ['web a', 'web b']],
    ['tests/web/known-gaps.txt', ['web a', 'web b']],
    ['scripts/lib/web-oracle.mjs', ['web a', 'web b', 'dom c']],
    ['scripts/run-dom-oracle.mjs', ['dom c']],
    ['scripts/lib/dom-oracle.mjs', ['dom c']],
    ['tests/dom/known-gaps.txt', ['dom c']],
  ];
  for (const [file, want] of SELECTS) {
    const { dir, git, base } = makeTwoSourceTree([
      otherEntry({ name: 'web a', gate: 'web:a' }),
      otherEntry({ name: 'web b', gate: 'web:b' }),
      otherEntry({ name: 'dom c', gate: 'dom:c' }),
    ]);
    try {
      changeAfterBase(dir, git, [file]);
      const { status, out } = listChanged(dir, base);
      const got = ['web a', 'web b', 'dom c'].filter((n) => out.includes(`  ${n}\n`));
      assert.deepEqual(got, want, `${file} must select exactly its suite's entries`);
      assert.equal(status, 0, out);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test('--changed counts an untracked file as changed', () => {
  // A gate file that exists only on disk is still a gate file that changed.
  // `git diff` never lists one; `ls-files --others` is the only thing that does.
  const { dir, base } = makeTwoSourceTree([
    entry(),
    otherEntry({ gate: 'node-test:fx/untracked.test.mjs' }),
  ]);
  try {
    writeFileSync(join(dir, 'fx', 'untracked.test.mjs'), OTHER_GATE);
    const { status, out } = listChanged(dir, base);
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed diffs the working tree, not just the commits', () => {
  // Iterating means uncommitted edits. Diffing base..HEAD would miss every one of
  // them and select nothing.
  const { dir, base } = makeTwoSourceTree([entry(), otherEntry()]);
  try {
    writeFileSync(join(dir, 'fx', 'other.test.mjs'), OTHER_GATE + '// uncommitted\n');
    const { status, out } = listChanged(dir, base);
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed keeps an odin: entry when a *_test.odin in its package changed', () => {
  // An odin: gate names a test, not a file, so the package's test files stand in
  // for "the gate's own file".
  const { dir, git, base } = makeTwoSourceTree([
    entry(),
    otherEntry({ gate: 'odin:pkg/x:main.t' }),
  ]);
  try {
    mkdirSync(join(dir, 'pkg', 'x'), { recursive: true });
    writeFileSync(join(dir, 'pkg', 'x', 'y_test.odin'), 'package main\n');
    git('add', '-A');
    git('commit', '-qm', 'add an odin test');
    const { status, out } = listChanged(dir, base);
    assert.equal(status, 0, out);
    assert.match(out, /1 of 2 mutation\(s\) affected/);
    assert.match(out, /second fixture dies when SECOND is broken/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('--changed with no resolvable base fails rather than selecting nothing', () => {
  // The fixture repo has no origin/master. Without MUTATION_BASE there is no diff
  // to take, and "nothing changed" would be a guess that exits 0.
  withTree([entry()], {}, (dir) => {
    const { status, out } = runClean(dir, ['--changed']);
    assert.equal(status, 1, out);
    assert.match(out, /no merge-base/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('an odin: build that leaves no executable is RED, never a stale one answering', () => {
  // gateOdin builds to a fixed path, so the BASELINE leaves a passing executable
  // there. The mutant build below exits 0 and writes nothing. Two guards stand
  // between that and a false SURVIVED: removing the previous executable first, and
  // reading a missing one as RED. Without the first, the baseline's binary runs and
  // passes; without the second, the runner spawns a path that is not there and the
  // verdict names nothing about the build.
  withTree(
    [entry({ gate: 'odin:pkg:main.t', expect_detail: 'odin build exited 0' })],
    {},
    (dir) => {
      const odin = odinStub(dir, { mutant: null });
      const { status, out } = runClean(dir, [], { ODIN: odin });
      assert.equal(status, 0, out);
      assert.match(out, /killed \(odin build exited 0\)/);
      assert.equal(sourceOf(dir), SOURCE);
    },
  );
});

test('an odin: gate links native archives built from the source it is judging', () => {
  // pkg/html's tests link the C shim's archive, which scripts/build-native-deps.sh
  // rebuilds when the .c is newer. `odin build` never does: without that step first, a
  // mutated shim is judged against the archive of the clean one (SURVIVED), and every
  // later odin: entry in the run against the mutant's. Here the "archive" is a copy of
  // the source the stand-in compiler reads.
  withTree([entry({ gate: 'odin:pkg:main.t', expect_detail: 'stub saw BROKEN' })], {}, (dir) => {
    mkdirSync(join(dir, 'scripts'), { recursive: true });
    writeFileSync(
      join(dir, 'scripts', 'build-native-deps.sh'),
      '#!/bin/sh\ncp "$(dirname "$0")/../fx/src.mjs" "$(dirname "$0")/../native.a"\n',
    );
    chmodSync(join(dir, 'scripts', 'build-native-deps.sh'), 0o755);
    const odin = join(dir, 'odin-archive-stub.sh');
    writeFileSync(
      odin,
      '#!/bin/sh\nfor a in "$@"; do case "$a" in -out:*) out="${a#-out:}" ;; esac; done\n' +
        'mkdir -p "$(dirname "$out")"\n' +
        'if grep -q BROKEN "$(dirname "$0")/native.a"; then\n' +
        `  printf '%s\\n' '#!/bin/sh' 'echo "[ERROR] stub saw BROKEN"; exit 1' > "$out"\n` +
        `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
        'chmod +x "$out"\n',
    );
    chmodSync(odin, 0o755);
    const { status, out } = runClean(dir, [], { ODIN: odin });
    assert.match(
      out,
      /killed \(\[ERROR\] stub saw BROKEN\)/,
      'the odin: gate linked a stale native archive',
    );
    assert.equal(status, 0, out);
  });
});

test('a run that mutated a C source leaves the native archives built from the restored one', () => {
  // An odin:-only run never builds bin/lava at the end, so nothing else would rebuild
  // the archive the last odin: gate built from a mutant: a bare `odin test pkg/html`
  // afterwards would link it. Here the "archive" is a copy of the C source.
  withTree(
    [
      entry({
        source: 'fx/shim.c',
        find: 'int x = 1;',
        replace: 'int x = 2;',
        gate: 'odin:pkg:main.t',
        expect_detail: 'stub saw the mutant',
      }),
    ],
    {},
    (dir) => {
      writeFileSync(join(dir, 'fx', 'shim.c'), 'int x = 1;\n');
      mkdirSync(join(dir, 'scripts'), { recursive: true });
      writeFileSync(
        join(dir, 'scripts', 'build-native-deps.sh'),
        '#!/bin/sh\ncp "$(dirname "$0")/../fx/shim.c" "$(dirname "$0")/../native.a"\n',
      );
      chmodSync(join(dir, 'scripts', 'build-native-deps.sh'), 0o755);
      execFileSync('git', ['add', '-A'], { cwd: dir });
      execFileSync('git', ['commit', '-qm', 'shim'], { cwd: dir });
      const odin = join(dir, 'odin-archive-stub.sh');
      writeFileSync(
        odin,
        '#!/bin/sh\nfor a in "$@"; do case "$a" in -out:*) out="${a#-out:}" ;; esac; done\n' +
          'mkdir -p "$(dirname "$out")"\n' +
          'if grep -q "x = 2" "$(dirname "$0")/native.a"; then\n' +
          `  printf '%s\\n' '#!/bin/sh' 'echo "[ERROR] stub saw the mutant"; exit 1' > "$out"\n` +
          `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
          'chmod +x "$out"\n',
      );
      chmodSync(odin, 0o755);
      const { status, out } = runClean(dir, [], { ODIN: odin });
      assert.match(out, /killed \(\[ERROR\] stub saw the mutant\)/, out);
      assert.equal(status, 0, out);
      assert.equal(
        readFileSync(join(dir, 'native.a'), 'utf8'),
        'int x = 1;\n',
        'a mutated C source left its archive behind',
      );
    },
  );
});

test('mutant builds get MUTATION_OPT; the restore build gets the caller’s level', () => {
  // The speed-up is only safe if the binary LEFT ON DISK is the one `make build`
  // would have made. `build` logs the LAVA_OPT it was given, so the last line is
  // the restore build and every earlier one is a baseline or mutant build.
  const dir = makeTree([entry({ gate: 'make:gate', expect_detail: 'make gate saw BROKEN' })]);
  try {
    writeFileSync(
      join(dir, 'Makefile'),
      'build:\n\t@mkdir -p bin && cp fx/src.mjs bin/lava && echo "$${LAVA_OPT:-unset}" >> bin/opt.log\n\n' +
        'gate: build\n\t@grep -q BROKEN bin/lava && { echo "make gate saw BROKEN"; exit 1; } || exit 0\n',
    );
    const { status, out } = runClean(dir);
    assert.equal(status, 0, out);
    const log = readFileSync(join(dir, 'bin', 'opt.log'), 'utf8')
      .trim()
      .split('\n');
    assert.ok(log.length >= 3, `baseline, mutant and restore builds expected, got ${log}`);
    assert.equal(log.at(-1), 'unset', 'restore build must not inherit MUTATION_OPT');
    assert.deepEqual([...new Set(log.slice(0, -1))], ['none'], 'mutant builds run at -o:none');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// --- `test`: one named test instead of the whole file ----------------------------

test('an entry that names its test is killed by that test alone', () => {
  withTree([entry({ test: 'value is expected' })], {}, (dir) => {
    const { status, out } = runClean(dir);
    assert.equal(status, 0, out);
    assert.match(out, /baseline node-test:fx\/gate\.test\.mjs#value is expected \.\.\. green/);
    assert.match(out, /killed/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('naming a test the mutation does not break is SURVIVED, even if another test goes red', () => {
  // The whole point of narrowing: the mutation breaks `value is expected`, but the
  // entry claims `other is untouched` pins it. Run whole-file, the gate goes red
  // and the entry would be judged on its expect_detail; narrowed, the named test
  // still passes, and that is the honest answer about the named test.
  withTree([entry({ test: 'other is untouched', expect_detail: '' })], {}, (dir) => {
    const { status, out } = runClean(dir);
    assert.equal(status, 1, out);
    assert.match(out, /SURVIVED/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('a test name that matches nothing is a red baseline, not a pass', () => {
  // node --test exits 0 when the name pattern matches no test, so without the
  // explicit "did it run" check a typo here is a green baseline and then SURVIVED
  // for a mutation nothing ever looked at — or, with a renamed test, silently so.
  withTree([entry({ test: 'value is expcted' })], {}, (dir) => {
    const { status, out } = runClean(dir);
    assert.equal(status, 1, out);
    assert.match(out, /already failing before any mutation/);
    assert.match(out, /did not run/);
    assert.doesNotMatch(out, /killed|SURVIVED/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('a test name is a literal, not a pattern', () => {
  // Two tests whose names differ only where `.` is a regex wildcard. The mutation
  // breaks `abc`; the entry names `a.c`, which keeps passing. As a literal, only
  // `a.c` runs and the honest verdict is SURVIVED. Reaching node as a pattern,
  // `a.c` would also select `abc`, whose failure would then count as this entry's
  // kill — a narrowed entry quietly judged on a test it did not name.
  const gate =
    "import test from 'node:test';\n" +
    "import assert from 'node:assert/strict';\n" +
    "import { VALUE } from './src.mjs';\n" +
    "test('a.c', () => {});\n" +
    "test('abc', () => assert.equal(VALUE, 'expected', 'THE-RECORDED-REASON'));\n";
  withTree([entry({ test: 'a.c' })], { gate }, (dir) => {
    const { status, out } = runClean(dir);
    assert.equal(status, 1, out);
    assert.match(out, /SURVIVED/);
    assert.doesNotMatch(out, /killed/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});

test('`test` on a gate that is not node-test: is refused', () => {
  withTree([entry({ gate: 'make:gate', test: 'value is expected' })], {}, (dir) => {
    const { status, out } = runClean(dir);
    assert.equal(status, 1, out);
    assert.match(out, /names a "test" but its gate is not node-test:/);
    assert.equal(sourceOf(dir), SOURCE);
  });
});
