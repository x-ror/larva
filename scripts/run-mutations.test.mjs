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

import test, { describe } from 'node:test';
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
import { availableParallelism, tmpdir } from 'node:os';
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
  fakeSystemd,
} from './lib/run-mutations-fixture.mjs';

// --report's rows, split into fields; [] when the file was never written.
const reportRows = (path) =>
  existsSync(path)
    ? readFileSync(path, 'utf8')
        .trimEnd()
        .split('\n')
        .map((l) => l.split('\t'))
    : [];

// Every case below runs at once, up to one per core: each is a runner subprocess
// waiting on its own gate subprocesses in its own throwaway tree, so nothing is shared
// but the CPU. One at a time the file took 6.3 s (node --test on it alone, 16 cores).
describe('run-mutations.mjs', { concurrency: availableParallelism() }, () => {
  test('a mutation that kills its gate for the recorded reason passes', async () => {
    await withTree([entry()], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /killed/);
      assert.match(out, /1\/1 test\(s\) died as recorded/);
      assert.equal(status, 0);
      assert.equal(sourceOf(dir), SOURCE, 'source must be restored');
    });
  });

  test('a mutation the gate does not notice is reported SURVIVED, exit 1', async () => {
    // The headline case: mutate only the comment, so the gate stays green. If the
    // runner reports this as killed it is not observing the gate at all.
    await withTree(
      [
        entry({
          find: '// fixture module — MARKER',
          replace: '// fixture module — MUTATED COMMENT',
          why: 'a comment-only change cannot affect the gate',
        }),
      ],
      {},
      async (dir) => {
        const report = join(dir, 'report.tsv');
        const { status, out } = await run(dir, [`--report=${report}`]);
        assert.match(out, /SURVIVED/, 'a gate that stayed green was not reported SURVIVED');
        assert.doesNotMatch(out, /died as recorded/);
        assert.equal(status, 1);
        assert.equal(sourceOf(dir), SOURCE);
        // The verdict a baseline is compared on: a row missing here reads as an entry
        // that never ran, not as one that survived.
        assert.equal(reportRows(report)[1]?.[3], 'SURVIVED', 'the report must record SURVIVED');
      },
    );
  });

  test('red for an UNRECORDED reason is WRONG REASON, not a kill', async () => {
    // This is 82d8a0e's entire point. The mutation breaks OTHER, so the gate goes
    // red — but on the assertion the entry does not name. Reporting that as "killed"
    // is how a mis-escaped replacement once looked like it worked.
    await withTree(
      [
        entry({
          find: "export const OTHER = 'untouched';",
          replace: "export const OTHER = 'BROKEN';",
          expect_detail: 'THE-RECORDED-REASON',
        }),
      ],
      {},
      async (dir) => {
        const report = join(dir, 'report.tsv');
        const { status, out } = await run(dir, [`--report=${report}`]);
        assert.match(
          out,
          /WRONG REASON/,
          'red for an unrecorded reason was not reported WRONG REASON',
        );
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

  test('a find that no longer matches is STALE and fails — never a skip', async () => {
    await withTree([entry({ find: 'THIS TEXT DOES NOT EXIST' })], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /STALE/);
      assert.match(out, /does not appear/);
      assert.equal(status, 1, 'a STALE entry did not fail the run');
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('an ambiguous find fails rather than patching an arbitrary occurrence', async () => {
    // The source must still satisfy the gate, or the run stops at the red baseline
    // and never reaches the ambiguity check — which is what the runner did on the
    // first version of this fixture, correctly.
    const dup =
      "// fixture module — MARKER\nexport const VALUE = 'expected';\nexport const OTHER = 'untouched';\nconst PAD = 'expected';\nexport const USED = PAD;\n";
    await withTree(
      [entry({ find: "'expected'", replace: "'y'" })],
      { source: dup },
      async (dir) => {
        const { status, out } = await run(dir);
        assert.match(out, /ambiguous/);
        assert.equal(status, 1);
        assert.equal(sourceOf(dir), dup);
      },
    );
  });

  test('a gate that is already red is refused, and nothing is patched', async () => {
    // "It went red" proves nothing about a gate that was already failing.
    const brokenSrc = SOURCE.replace("'expected'", "'ALREADY-BROKEN'");
    await withTree([entry()], { source: brokenSrc }, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /already failing before any mutation/);
      assert.equal(status, 1);
      assert.equal(sourceOf(dir), brokenSrc, 'must not patch after refusing');
    });
  });

  test('a journal that cannot be written stops the run, not as a STALE entry', async (t) => {
    // The journal (the git dir) is what lets the run after a SIGKILL name its leftover.
    // Unwritable, every entry read as STALE: a fault in the tree, not in the manifest.
    if (process.getuid?.() === 0) return t.skip('root writes through a read-only directory');
    await withTree([entry()], {}, async (dir) => {
      chmodSync(join(dir, '.git'), 0o555);
      try {
        const { status, out } = await run(dir);
        assert.match(
          out,
          /cannot write the mutation journal/,
          `an unwritable journal was not reported:\n${out}`,
        );
        assert.doesNotMatch(out, /STALE/);
        assert.equal(status, 1);
        assert.equal(sourceOf(dir), SOURCE);
      } finally {
        chmodSync(join(dir, '.git'), 0o755);
      }
    });
  });

  test('a dirty source is refused, since it could not be restored', async () => {
    await withTree([entry()], {}, async (dir) => {
      writeFileSync(join(dir, 'fx', 'src.mjs'), SOURCE + '// uncommitted\n');
      const { status, out } = await run(dir);
      assert.match(out, /uncommitted changes/);
      assert.equal(status, 1);
    });
  });

  // The next two cases were ONE case with a disjunction —
  // `/escapes the repo root|git status failed/` — and a review proved that pinned
  // neither guard: deleting the containment check alone left 16/16 green, and so did
  // deleting the git-status check alone. Only removing both went red. They are split
  // so each asserts its own message, with no alternation.
  test('a source escaping the repo root is refused by the containment check', async () => {
    // Containment runs before git is asked anything, so the verdict can only come
    // from the path check. The unique name keeps concurrent runs from racing on a
    // shared tmpdir entry. Manifest source and the file we create MUST agree —
    // otherwise the runner never sees the outside file and "untouched" asserts
    // nothing.
    const name = `escape-${process.pid}.mjs`;
    await withTree([entry({ source: `sub/../../${name}` })], {}, async (dir) => {
      const outside = join(dir, '..', name);
      writeFileSync(outside, 'outside\n');
      try {
        const { status, out } = await run(dir);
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

  test('a git status that FAILS is not read as clean', async () => {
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
      const { status, out } = await run(dir);
      assert.equal(status, 1);
      assert.match(out, /git status failed/);
      assert.doesNotMatch(out, /escapes the repo root/, 'must fail on git, not on containment');
      assert.equal(readFileSync(join(dir, 'fx', 'src.mjs'), 'utf8'), SOURCE, 'nothing patched');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('a symlink pointing out of the repo is refused, not followed', async () => {
    // The containment check is LEXICAL unless it resolves: `resolve()` does not follow
    // symlinks and `readFileSync`/`writeFileSync` do, so an in-repo link to an
    // out-of-root file passed the prefix test and the runner rewrote the target.
    // Reproduced by a review before realpathSync was added.
    await withTree([entry({ source: 'fx/link.mjs' })], {}, async (dir) => {
      const outside = join(dir, '..', `victim-${process.pid}.mjs`);
      writeFileSync(outside, 'DO-NOT-TOUCH\n');
      try {
        symlinkSync(outside, join(dir, 'fx', 'link.mjs'));
        const { status, out } = await run(dir);
        assert.equal(status, 1);
        assert.match(out, /escapes the repo root/);
        assert.equal(readFileSync(outside, 'utf8'), 'DO-NOT-TOUCH\n', 'target must be untouched');
      } finally {
        rmSync(outside, { force: true });
      }
    });
  });

  test('a make: gate leaves the binary rebuilt from RESTORED source', async () => {
    // needsBuild/dirtiesBinary had no coverage at all: every other fixture uses a
    // `node-test:` gate, so neither the compat-implies-build rule nor the
    // make-dirties-the-binary rule ever executed under test. The bug that split fixed
    // was security-relevant — a `--filter` over make: entries finished with a clean
    // git tree, a success message, and a bin/lava built from the mutated source.
    const dir = makeTree([
      {
        name: 'fixture dies when VALUE is broken',
        why: 'the make gate must observe VALUE through the built artifact',
        class: 'gate',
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
      const { status, out } = await run(dir);
      assert.equal(status, 0, out);
      assert.match(out, /killed/);
      // The point of the case: the artifact on disk must be the RESTORED source, not
      // the mutated one the gate just built from.
      assert.equal(
        readFileSync(join(dir, 'bin', 'lava'), 'utf8'),
        SOURCE,
        'binary must be rebuilt',
      );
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
  const fakeOracle = (
    suite,
    { ran } = {},
  ) => `import { appendFileSync, readFileSync } from 'node:fs';
const names = process.argv.slice(2);
appendFileSync('bin/oracle.log', ${JSON.stringify(suite)} + ' ' + names.join(' ') + '\\n');
const broken = readFileSync(process.env.LAVA_BIN, 'utf8').includes('BROKEN');
if (broken) console.log('FAIL ' + names[0] + '\\n      got:  "THE-MUTANT-OUTPUT"');
console.log(${JSON.stringify(suite)} + ' oracle: ' + (${ran === undefined ? 'broken ? 0 : 1' : ran}) + ' pass, 0 known, ' + (broken ? 1 : 0) + ' fail');
process.exitCode = broken ? 1 : 0;
`;

  async function withOracleTree(suite, mutations, fn, oracle = fakeOracle(suite)) {
    const dir = makeTree(mutations);
    try {
      mkdirSync(join(dir, 'scripts'), { recursive: true });
      mkdirSync(join(dir, 'bin'), { recursive: true });
      writeFileSync(join(dir, 'scripts', `run-${suite}-oracle.mjs`), oracle);
      writeFileSync(join(dir, 'Makefile'), 'build:\n\t@mkdir -p bin && cp fx/src.mjs bin/lava\n');
      return await fn(dir, { LAVA_BIN: join(dir, 'bin', 'lava') });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
  // '' when the stand-in never ran, so that reads as the assertion's own message.
  const oracleLog = (dir) => {
    const log = join(dir, 'bin', 'oracle.log');
    return existsSync(log) ? readFileSync(log, 'utf8') : '';
  };

  test('a web: gate runs the web oracle on its one case, against the mutant build', async () => {
    await withOracleTree(
      'web',
      [entry({ gate: 'web:the-case', expect_detail: 'got:  "THE-MUTANT-OUTPUT"' })],
      async (dir, env) => {
        const { status, out } = await runClean(dir, [], env);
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

  test("a web: entry's timeout_ms reaches the oracle runner as its case bound, the mutant run only", async () => {
    // The real runner kills a case's lava at CASE_TIMEOUT_SEC (default 30 s) and still
    // reports the got: line; a mutant case that never ends waited all 30 s of it.
    const oracle = fakeOracle('web').replace(
      "appendFileSync('bin/oracle.log',",
      "appendFileSync('bin/oracle.log', 'case bound ' + (process.env.CASE_TIMEOUT_SEC ?? 'unset') + ' ' +",
    );
    await withOracleTree(
      'web',
      [
        entry({
          gate: 'web:the-case',
          expect_detail: 'got:  "THE-MUTANT-OUTPUT"',
          timeout_ms: 2500,
        }),
      ],
      async (dir, env) => {
        const { status, out } = await runClean(dir, [], env);
        assert.equal(
          oracleLog(dir),
          'case bound unset web the-case\ncase bound 2.5 web the-case\n',
          'the entry timeout_ms did not reach the oracle runner as CASE_TIMEOUT_SEC',
        );
        assert.match(out, /killed \(FAIL the-case/);
        assert.equal(status, 0, out);
      },
      oracle,
    );
  });

  test('a red web: gate reports the first differing line, not only the case name', async () => {
    // The runner prints a mismatch as `FAIL <case>` then the first differing line and
    // the mutant's stderr, then a summary table. The verdict kept `FAIL <case>` and the
    // table's tail, so an entry could record no more than WHICH case went red — and a
    // mutant that crashed the case read the same as one that changed its output.
    const oracle = `import { readFileSync } from 'node:fs';
const name = process.argv[2];
const broken = readFileSync(process.env.LAVA_BIN, 'utf8').includes('BROKEN');
if (broken) {
  console.log('FAIL ' + name);
  console.log('    exit code 1 (want 0)');
  console.log('    first difference at line 2:');
  console.log('      want: "fine"');
  console.log('      got:  "THE-MUTANT-LINE"');
  console.log('    stderr:');
  console.log('      TypeError: THE-MUTANT-STDERR');
}
for (const a of ['area        pass known fail', 'x           1 0 0', 'y           1 0 0', 'z           1 0 0'])
  console.log(a);
console.log('web oracle: ' + (broken ? 0 : 1) + ' pass, 0 known, ' + (broken ? 1 : 0) + ' fail');
process.exitCode = broken ? 1 : 0;
`;
    await withOracleTree(
      'web',
      [
        entry({ gate: 'web:the-case', expect_detail: 'got:  "THE-MUTANT-LINE"' }),
        entry({
          name: 'the same case, read by its stderr',
          gate: 'web:the-case',
          expect_detail: 'TypeError: THE-MUTANT-STDERR',
        }),
      ],
      async (dir, env) => {
        const { status, out } = await runClean(dir, [], env);
        assert.doesNotMatch(out, /WRONG REASON/, `the verdict lost the mismatch line:\n${out}`);
        assert.match(out, /exit code 1 \(want 0\)/, 'the verdict lost the exit code line');
        assert.equal(status, 0, out);
      },
      oracle,
    );
  });

  test('a dom: gate runs the dom oracle on its one case', async () => {
    await withOracleTree(
      'dom',
      [entry({ gate: 'dom:a-case.page', expect_detail: 'got:  "THE-MUTANT-OUTPUT"' })],
      async (dir, env) => {
        const { status, out } = await runClean(dir, [], env);
        assert.equal(
          oracleLog(dir),
          'dom a-case.page\ndom a-case.page\n',
          'the dom oracle must run',
        );
        assert.match(out, /killed \(FAIL a-case\.page/);
        assert.equal(status, 0, out);
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
  });

  test('a mutant build the memory cap kills is scored as a cap kill, not an ordinary red', async () => {
    // Through the stand-in systemd: the mutant's `make build` dies as a cap kill does.
    // Scored as an ordinary red, the visible opt-out (expect_detail '') took it as KILLED.
    await withOracleTree(
      'web',
      [entry({ gate: 'web:the-case', expect_detail: '' })],
      async (dir, env) => {
        writeFileSync(
          join(dir, 'Makefile'),
          'build:\n\t@mkdir -p bin && if grep -q BROKEN fx/src.mjs; then ' +
            'touch "$$FAKE_SYSTEMD/$$FAKE_UNIT.oom"; kill -KILL $$$$; fi; cp fx/src.mjs bin/lava\n',
        );
        const sd = fakeSystemd(dir);
        const { status, out } = await runClean(dir, [], {
          ...env,
          ...sd.env,
          MUTATION_MEMORY_MAX: '64M',
        });
        assert.match(
          out,
          /WRONG REASON\n.*\n\s+got: gate killed by the memory cap/,
          `a cap-killed mutant build was scored as an ordinary red:\n${out}`,
        );
        assert.equal(status, 1, out);
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
  });

  test('a web: mutant that does not build is scored, and the run goes on', async () => {
    // build() throws on a failed `make build`. Thrown inside the loop, one entry whose
    // replacement does not compile ended the run with no verdict, no report row, and
    // every later entry unrun — where its make:test-web form got a verdict from the red
    // make and the run continued. Scored like that make: gate: red, with the build's
    // own diagnosis as the detail, so the recorded reason decides KILLED or WRONG REASON.
    await withOracleTree(
      'web',
      [
        entry({ name: 'does not compile', replace: "export const VALUE = 'NOCOMPILE';" }),
        entry({ name: 'compiles', expect_detail: 'got:  "THE-MUTANT-OUTPUT"' }),
      ].map((e) => ({ ...e, gate: 'web:the-case' })),
      async (dir, env) => {
        writeFileSync(
          join(dir, 'Makefile'),
          'build:\n\t@mkdir -p bin && if grep -q NOCOMPILE fx/src.mjs; then echo "Error: the mutant does not compile"; exit 1; fi; cp fx/src.mjs bin/lava\n',
        );
        const report = join(dir, 'report.tsv');
        const { status, out } = await runClean(dir, [`--report=${report}`], env);
        assert.match(out, /\[2\/2\] compiles/, 'a build failure must not abort the run');
        const rows = reportRows(report);
        assert.deepEqual(rows[1]?.slice(1, 4), [
          'does not compile',
          'web:the-case',
          'WRONG REASON',
        ]);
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

  test('a web: gate judges the tree’s bin/lava, never an inherited LAVA_BIN', async () => {
    // build() always writes <root>/bin/lava. `make test-web` set LAVA_BIN to that path
    // itself; a gate that passed the caller's LAVA_BIN on would judge a binary no mutant
    // was ever built into, and every web:/dom: entry would read SURVIVED.
    await withOracleTree(
      'web',
      [entry({ gate: 'web:the-case', expect_detail: 'got:  "THE-MUTANT-OUTPUT"' })],
      async (dir) => {
        const decoy = join(dir, 'decoy-lava');
        writeFileSync(decoy, SOURCE);
        const { status, out } = await runClean(dir, [], { LAVA_BIN: decoy });
        assert.doesNotMatch(
          out,
          /SURVIVED/,
          'the oracle must judge the tree’s bin/lava, not an inherited LAVA_BIN',
        );
        assert.equal(status, 0, out);
      },
    );
  });

  test('an oracle run that reports no case is a red baseline, not a pass', async () => {
    // A selection that runs nothing exits 0 with "0 pass, 0 known, 0 fail". Read by
    // status alone that is a green baseline, and then SURVIVED for a mutation no case
    // ever observed — the node-test: "no such test" hole, in the oracle gates.
    await withOracleTree(
      'web',
      [entry({ gate: 'web:the-case', expect_detail: 'got:  "THE-MUTANT-OUTPUT"' })],
      async (dir, env) => {
        const { status, out } = await runClean(dir, [], env);
        assert.match(out, /ran no case/, 'a run of no case must not be a green baseline');
        assert.match(out, /already failing before any mutation/);
        assert.equal(status, 1, out);
        assert.doesNotMatch(out, /killed|SURVIVED/);
        assert.equal(sourceOf(dir), SOURCE);
      },
      fakeOracle('web', { ran: 0 }),
    );
  });

  test('a web: or dom: gate that names no case is refused', async () => {
    // The oracle runners treat an empty argv as "every case", so an entry whose case
    // is missing would quietly widen back to the whole suite.
    for (const gate of ['web:', 'dom:']) {
      await withTree([entry({ gate })], {}, async (dir) => {
        const { status, out } = await runClean(dir);
        assert.match(out, /names no case/, `${gate} with no case must be refused before it runs`);
        assert.equal(status, 1, out);
        assert.equal(sourceOf(dir), SOURCE);
      });
    }
  });

  test('--report writes one TSV row per entry with its verdict and seconds', async () => {
    await withTree(
      [entry({ name: 'first' }), entry({ name: 'second', find: 'NOPE' })],
      {},
      async (dir) => {
        const path = join(dir, 'report.tsv');
        const { status, out } = await runClean(dir, [`--report=${path}`]);
        assert.equal(status, 1, out);
        const rows = reportRows(path);
        assert.deepEqual(rows[0], ['index', 'name', 'gate', 'verdict', 'seconds', 'detail']);
        assert.equal(rows.length, 3, 'one row per entry');
        const [i1, n1, g1, v1, s1, d1] = rows[1];
        assert.deepEqual([i1, n1, g1, v1], ['1', 'first', 'node-test:fx/gate.test.mjs', 'killed']);
        assert.match(s1, /^\d+\.\d$/);
        assert.match(d1, /THE-RECORDED-REASON/);
        assert.deepEqual(rows[2].slice(0, 4), [
          '2',
          'second',
          'node-test:fx/gate.test.mjs',
          'STALE',
        ]);
        assert.match(rows[2][5], /does not appear/);
      },
    );
  });

  test('a replacement containing $-substitution patterns is written literally', async () => {
    // With String.replace and a string pattern, `$&` and `$'` expand. A manifest
    // entry would then apply a patch nobody wrote, and "went red" would be reported
    // about it.
    const repl = 'export const VALUE = "$& and $\' and $1";';
    await withTree(
      [entry({ replace: repl, expect_detail: 'THE-RECORDED-REASON' })],
      {},
      async (dir) => {
        const { status, out } = await run(dir);
        assert.match(out, /killed/);
        assert.equal(status, 0);
        assert.equal(sourceOf(dir), SOURCE);
        assert.doesNotMatch(out, /\$& and/, 'the runner should not echo an expanded patch');
      },
    );
  });

  test('an empty manifest fails rather than reading as a pass', async () => {
    await withTree([], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /no mutations/);
      assert.equal(status, 1);
    });
  });

  test('a --filter matching nothing fails rather than reporting 0/0 ok', async () => {
    await withTree([entry()], {}, async (dir) => {
      const { status, out } = await run(dir, ['--filter=nothing-matches-this']);
      assert.match(out, /no mutation matches/);
      assert.equal(status, 1);
    });
  });

  test('a mutation whose replace equals its find is refused, not run', async () => {
    // It patches nothing, so its gate stays green and the run reports SURVIVED about a
    // break nobody made; refused up front, before any gate runs.
    const e = entry({ replace: entry().find });
    await withTree([e], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(
        out,
        /mutation "fixture dies when VALUE is broken" does not change anything/,
        'a no-op mutation was not refused',
      );
      assert.doesNotMatch(out, /baseline/, 'a no-op mutation reached the baseline');
      assert.equal(status, 1);
    });
  });

  test('an entry without a class, or with one not in the list, is refused', async () => {
    // The class says what the mutated code protects; the manifest is cut and read by it,
    // so a missing or misspelt one must not read as "no class, keep it anyway".
    const bare = entry();
    delete bare.class;
    for (const [e, why] of [
      [bare, /mutation "fixture dies when VALUE is broken" has no "class"/],
      [
        entry({ class: 'parity-ish' }),
        /has class "parity-ish" — one of security, isolation, lifetime, parity, gate/,
      ],
    ]) {
      await withTree([e], {}, async (dir) => {
        const { status, out } = await run(dir);
        assert.match(out, why, `a bad class was not refused:\n${out}`);
        assert.doesNotMatch(out, /baseline/);
        assert.equal(status, 1);
      });
    }
  });

  test("an expect_detail that is only the test's name is refused", async () => {
    // node:test prints the failing test's name on its ✖ line, so such an entry matches
    // whenever that test goes red, for ANY reason: it records which test, never why.
    // Odin's [ERROR] line names the test too, so the same holds for an odin: gate.
    for (const e of [
      entry({ test: 'value is expected', expect_detail: 'value is expected' }),
      entry({
        test: 'value is expected',
        expect_detail: ['THE-RECORDED-REASON', 'value is expected'],
      }),
      entry({ gate: 'odin:pkg:main.the_test', expect_detail: 'the_test' }),
      entry({ gate: 'odin:pkg:main.the_test', expect_detail: 'main.the_test' }),
    ]) {
      await withTree([e], {}, async (dir) => {
        const { status, out } = await run(dir);
        assert.match(
          out,
          /expect_detail is only its test's name — record the assertion message/,
          `a test-name expect_detail was not refused: ${JSON.stringify(e.expect_detail)}`,
        );
        assert.equal(status, 1);
      });
    }
  });

  test("a web:/dom: expect_detail that is only the case's name is refused", async () => {
    // A red oracle case prints `FAIL <case>` (a dom: case per view, `FAIL <case>.<view>`)
    // for ANY failure, so an entry recording the case's name or that line records which
    // case went red, never why — the oracle's form of a test-name expect_detail.
    for (const e of [
      entry({ gate: 'web:the-case', expect_detail: 'the-case' }),
      entry({ gate: 'web:the-case', expect_detail: 'FAIL the-case' }),
      entry({ gate: 'dom:a-case.page', expect_detail: 'a-case.page.tree' }),
      entry({
        gate: 'dom:a-case.page',
        expect_detail: ['got:  "x"', 'FAIL a-case.page.serialize'],
      }),
    ]) {
      await withTree([e], {}, async (dir) => {
        const { status, out } = await run(dir);
        assert.match(
          out,
          /expect_detail is only its test's name — record the assertion message/,
          `a case-name expect_detail was not refused: ${JSON.stringify(e.expect_detail)}`,
        );
        assert.equal(status, 1);
      });
    }
  });

  test('expect_detail is required, so an entry cannot silently opt out of it', async () => {
    const e = entry();
    delete e.expect_detail;
    await withTree([e], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /missing "expect_detail"/);
      assert.equal(status, 1);
    });
  });

  test('an explicit empty expect_detail is allowed — the opt-out must be visible', async () => {
    await withTree([entry({ expect_detail: '' })], {}, async (dir) => {
      const { status, out } = await run(dir);
      assert.match(out, /killed/);
      assert.equal(status, 0);
    });
  });

  test('a deletion mutation (empty replace) is allowed and applied literally', async () => {
    // Deleting a guard clause is the canonical mutation, so `replace: ''` must be a
    // valid entry rather than a validation error — it was rejected as "missing", and
    // the workaround was a fake non-empty replacement that no longer described the
    // break being tested.
    await withTree(
      [
        entry({
          find: "export const VALUE = 'expected';\n",
          replace: '',
          expect_detail: 'src.mjs',
        }),
      ],
      {},
      async (dir) => {
        const { status, out } = await run(dir);
        assert.doesNotMatch(out, /missing "replace"/);
        assert.match(out, /killed/);
        assert.equal(status, 0);
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
  });

  test('expect_detail as an array accepts any alternative', async () => {
    // Hang pins fail as timeout on some runners and RangeError on others; the
    // manifest records both with a string[]. Any one match is a kill.
    await withTree(
      [
        entry({
          replace: "export const VALUE = 'broken';",
          expect_detail: ['NO-MATCH-A', 'THE-RECORDED-REASON', 'NO-MATCH-B'],
        }),
      ],
      {},
      async (dir) => {
        const { status, out } = await run(dir);
        assert.equal(status, 0, out);
        assert.match(out, /killed/);
      },
    );
  });

  test('expect_detail as an array rejects when none match', async () => {
    await withTree(
      [
        entry({
          replace: "export const VALUE = 'broken';",
          expect_detail: ['NO-MATCH-A', 'NO-MATCH-B'],
        }),
      ],
      {},
      async (dir) => {
        const { status, out } = await run(dir);
        assert.equal(status, 1, out);
        assert.match(out, /WRONG REASON/);
      },
    );
  });

  test('--list reports without patching anything', async () => {
    await withTree([entry()], {}, async (dir) => {
      const { status, out } = await run(dir, ['--list']);
      assert.equal(status, 0);
      assert.match(out, /fixture dies when VALUE is broken/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('--shard slices are disjoint, cover every entry, and keep a gate together', async () => {
    // Three gate keys: the whole file, and two `test`-narrowed runs of it.
    const entries = [
      entry({ name: 'whole-a' }),
      entry({ name: 'whole-b' }),
      entry({ name: 'value-a', test: 'value is expected' }),
      entry({ name: 'other-a', test: 'other is untouched' }),
    ];
    await withTree(entries, {}, async (dir) => {
      const names = async (shard) => {
        const { status, out } = await run(dir, ['--list', `--shard=${shard}`]);
        assert.equal(status, 0, out);
        return entries.map((e) => e.name).filter((n) => out.includes(`  ${n}\n`));
      };
      const one = await names('1/2');
      const two = await names('2/2');
      assert.equal(one.filter((n) => two.includes(n)).length, 0, 'an entry ran in two shards');
      assert.deepEqual([...one, ...two].sort(), entries.map((e) => e.name).sort());
      // whole-a and whole-b share a gate, so one baseline: never split.
      assert.equal(one.includes('whole-a'), one.includes('whole-b'));
    });
  });

  test('a malformed --shard fails rather than running everything', async () => {
    await withTree([entry()], {}, async (dir) => {
      for (const bad of ['3/2', '0/2', 'x']) {
        const { status, out } = await run(dir, ['--list', `--shard=${bad}`]);
        assert.equal(status, 1, `--shard=${bad}: ${out}`);
        assert.match(out, /--shard must be i\/n/);
      }
    });
  });

  // A gate that never goes red: every mutation of the fixture survives it.
  const BLIND = 'node-test:fx/blind.test.mjs';
  const blindTree = (mutations, fn) =>
    withTree(mutations, {}, async (dir) => {
      writeFileSync(
        join(dir, 'fx', 'blind.test.mjs'),
        "import test from 'node:test';\ntest('blind', () => {});\n",
      );
      execFileSync('git', ['add', '-A'], { cwd: dir });
      execFileSync('git', ['commit', '-qm', 'blind gate'], { cwd: dir });
      return fn(dir);
    });

  test('a quarantined survivor is printed and counted apart, and does not fail the run', async () => {
    const q = entry({ gate: BLIND, quarantine: '#191 — survives on 4 cores only' });
    await blindTree([q], async (dir) => {
      const { status, out } = await runClean(dir);
      assert.match(out, /\.\.\. [\d.]+s SURVIVED \[quarantined #191\]/, 'no quarantine tag');
      assert.match(
        out,
        /1 quarantined mutation\(s\) not killed, not counted as failures \(#191\):\n {2}fixture dies/,
        `the summary did not count the quarantined survivor apart:\n${out}`,
      );
      assert.match(out, /mutation gate ok: 0\/0 test\(s\) died as recorded; 1 quarantined/);
      assert.equal(status, 0, `a quarantined survivor failed the run:\n${out}`);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a quarantine covers only its own entry: another survivor still fails the run', async () => {
    const q = entry({ name: 'quarantined one', gate: BLIND, quarantine: '#191 — flaky' });
    const plain = entry({ name: 'plain one', gate: BLIND });
    await blindTree([q, plain], async (dir) => {
      const { status, out } = await runClean(dir);
      assert.match(out, /mutation gate FAILED: 1\/1 mutation/, `wrong failure count:\n${out}`);
      assert.match(out, /1 quarantined mutation\(s\) not killed/);
      assert.equal(status, 1, `a plain survivor beside a quarantined one passed:\n${out}`);
    });
  });

  test('a STALE quarantined entry still fails the run', async () => {
    // Quarantine covers a flaky verdict, not rot: a find that no longer matches would
    // otherwise sit in the summary as "quarantined not killed" with exit 0 forever.
    const q = entry({ find: 'NOT IN THE SOURCE', quarantine: '#191 — flaky' });
    await withTree([q], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.match(out, /STALE \[quarantined #191\]/);
      assert.match(
        out,
        /mutation gate FAILED: 1\//,
        `a STALE quarantined entry did not fail the run:\n${out}`,
      );
      assert.equal(status, 1, out);
    });
  });

  test('a quarantined entry that is killed reads as killed, tagged', async () => {
    await withTree([entry({ quarantine: 'x-ror/larva/issues/191 — flaky' })], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.match(out, /killed \[quarantined #191\] \(/);
      assert.match(out, /mutation gate ok: 1\/1 test\(s\) died as recorded\./);
      assert.equal(status, 0, out);
    });
  });

  test('a quarantine with no issue reference is refused', async () => {
    for (const quarantine of ['flaky on CI', '', 'see 191', 42]) {
      await withTree([entry({ quarantine })], {}, async (dir) => {
        const { status, out } = await runClean(dir);
        assert.equal(status, 1, `quarantine ${JSON.stringify(quarantine)} was accepted:\n${out}`);
        assert.match(out, /quarantine/);
        assert.doesNotMatch(out, /baseline/, 'a refused quarantine still ran a gate');
      });
    }
  });

  test('every mutation runs — one failure does not abort the rest', async () => {
    await withTree(
      [entry({ name: 'first' }), entry({ name: 'second', find: 'NOPE' })],
      {},
      async (dir) => {
        const { status, out } = await run(dir);
        assert.match(out, /\[1\/2\]/);
        assert.match(out, /\[2\/2\]/);
        assert.match(out, /STALE/);
        assert.equal(status, 1);
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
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
    class: 'gate',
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

  test('--changed runs only the entries whose source the diff touches', async () => {
    const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      // Touch the first source without changing what its gate asserts on.
      writeFileSync(join(dir, 'fx', 'src.mjs'), SOURCE.replace('MARKER', 'MARKER edited'));
      git('commit', '-qam', 'touch first source');
      const { status, out } = await runClean(dir, ['--changed'], { MUTATION_BASE: base });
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

  test('--changed with nothing affected exits 0 and says it is not a full pass', async () => {
    const { dir, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      const { status, out } = await runClean(dir, ['--changed'], { MUTATION_BASE: base });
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

  test('--changed keeps an entry that is new in the manifest even if its source is untouched', async () => {
    const { dir, git, base } = makeTwoSourceTree([entry()]);
    try {
      writeFileSync(
        join(dir, 'manifest.json'),
        JSON.stringify({ mutations: [entry(), otherEntry()] }, null, 2),
      );
      git('commit', '-qam', 'record a second mutation');
      const { status, out } = await runClean(dir, ['--changed'], { MUTATION_BASE: base });
      assert.equal(status, 0, out);
      assert.match(out, /1 of 2 mutation\(s\) affected/);
      assert.match(out, /second fixture dies when SECOND is broken/);
      assert.match(out, /killed/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed keeps an entry whose gate file changed', async () => {
    const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      writeFileSync(join(dir, 'fx', 'other.test.mjs'), OTHER_GATE + '// edited\n');
      git('commit', '-qam', 'edit the second gate');
      const { status, out } = await runClean(dir, ['--changed'], { MUTATION_BASE: base });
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
  const listChanged = (dir, base) =>
    runClean(dir, ['--changed', '--list'], { MUTATION_BASE: base });

  test('--changed sees a renamed gate file under its OLD name', async () => {
    // `git diff --name-only` follows renames and lists only the new path, so an entry
    // still naming the old one was never selected: "0 of 2 affected", exit 0, while
    // the full gate dies on a baseline that cannot find its file.
    const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      git('mv', 'fx/other.test.mjs', 'fx/renamed.test.mjs');
      git('commit', '-qm', 'rename the second gate');
      const { status, out } = await listChanged(dir, base);
      assert.equal(status, 0, out);
      assert.match(out, /1 of 2 mutation\(s\) affected/);
      assert.match(out, /second fixture dies when SECOND is broken/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed runs everything when the build machinery changed', async () => {
    // A changed build script or runner means no entry's earlier verdict is evidence;
    // the promise route-gates and gates.md both make on --changed's behalf.
    const { dir, git, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      mkdirSync(join(dir, 'scripts'), { recursive: true });
      writeFileSync(join(dir, 'scripts', 'build.sh'), '#!/bin/sh\n');
      git('add', 'scripts/build.sh');
      git('commit', '-qm', 'touch the build script');
      const { status, out } = await listChanged(dir, base);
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

  test('--changed: a Makefile change adds only the make: entries', async () => {
    // A make: gate runs a Makefile recipe, so a Makefile edit can change its answer.
    // No other kind reads the Makefile beyond `make build`, whose recipe is one call
    // into scripts/build.sh — machinery in its own right — so a Makefile edit used to
    // re-run all ~540 entries for the ~75 it can reach.
    const { dir, git, base } = makeTwoSourceTree([
      entry(),
      otherEntry({ name: 'an oracle entry', gate: 'web:some-case' }),
      // A target with an inputs row: one without is kept on any diff.
      otherEntry({ name: 'a make entry', gate: 'make:test-bench-pages-smoke' }),
    ]);
    try {
      writeFileSync(join(dir, 'Makefile'), 'build:\n\ttrue\n');
      git('add', 'Makefile');
      git('commit', '-qm', 'touch the Makefile');
      const { status, out } = await listChanged(dir, base);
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

  test('--changed keeps a web: entry when its own case changed, and no other', async () => {
    const { dir, git, base } = makeTwoSourceTree([
      otherEntry({ name: 'case a entry', gate: 'web:a' }),
      otherEntry({ name: 'case b entry', gate: 'web:b' }),
    ]);
    try {
      changeAfterBase(dir, git, ['tests/web/cases/a.expected']);
      const { status, out } = await listChanged(dir, base);
      assert.match(out, /case a entry/, 'a web: entry must be selected when its case changed');
      assert.doesNotMatch(out, /case b entry/, 'another case must not select it');
      assert.equal(status, 0, out);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed keeps a dom: entry when its view pin changed, matching the case exactly', async () => {
    // A dom case is pinned per view, <case>.<view>.lava, and case names carry dots
    // themselves (x.page, x.frag-tr): x.page.tree.lava belongs to x.page, never to x.
    const { dir, git, base } = makeTwoSourceTree([
      otherEntry({ name: 'page case entry', gate: 'dom:x.page' }),
      otherEntry({ name: 'bare case entry', gate: 'dom:x' }),
    ]);
    try {
      changeAfterBase(dir, git, ['tests/dom/known/x.page.tree.lava']);
      const { status, out } = await listChanged(dir, base);
      assert.match(
        out,
        /page case entry/,
        'a dom: entry must be selected when its view pin changed',
      );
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

  test("--changed keeps a dom: page case's entry when its sidecar script changed", async () => {
    // A page case loads its external scripts from cases/<case>.<x>.js; they decide its
    // views as much as its HTML does. x.page.1.js belongs to x.page, never to x.
    const { dir, git, base } = makeTwoSourceTree([
      otherEntry({ name: 'page case entry', gate: 'dom:x.page' }),
      otherEntry({ name: 'bare case entry', gate: 'dom:x' }),
    ]);
    try {
      changeAfterBase(dir, git, ['tests/dom/cases/x.page.1.js']);
      const { status, out } = await listChanged(dir, base);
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

  test("--changed keeps the html5lib corpus test's entries when the corpus data changed", async () => {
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
        const { status, out } = await listChanged(dir, base);
        const got = ['corpus', 'html other', 'dom c'].filter((n) => out.includes(`  ${n}\n`));
        assert.deepEqual(got, want, `${file} did not select exactly the entries that read it`);
        assert.equal(status, 0, out);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }
  });

  test('--changed keeps every entry of a suite whose runner, libs or known-gaps changed', async () => {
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
        const { status, out } = await listChanged(dir, base);
        const got = ['web a', 'web b', 'dom c'].filter((n) => out.includes(`  ${n}\n`));
        assert.deepEqual(got, want, `${file} must select exactly its suite's entries`);
        assert.equal(status, 0, out);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }
  });

  test('--changed counts an untracked file as changed', async () => {
    // A gate file that exists only on disk is still a gate file that changed.
    // `git diff` never lists one; `ls-files --others` is the only thing that does.
    const { dir, base } = makeTwoSourceTree([
      entry(),
      otherEntry({ gate: 'node-test:fx/untracked.test.mjs' }),
    ]);
    try {
      writeFileSync(join(dir, 'fx', 'untracked.test.mjs'), OTHER_GATE);
      const { status, out } = await listChanged(dir, base);
      assert.equal(status, 0, out);
      assert.match(out, /1 of 2 mutation\(s\) affected/);
      assert.match(out, /second fixture dies when SECOND is broken/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed diffs the working tree, not just the commits', async () => {
    // Iterating means uncommitted edits. Diffing base..HEAD would miss every one of
    // them and select nothing.
    const { dir, base } = makeTwoSourceTree([entry(), otherEntry()]);
    try {
      writeFileSync(join(dir, 'fx', 'other.test.mjs'), OTHER_GATE + '// uncommitted\n');
      const { status, out } = await listChanged(dir, base);
      assert.equal(status, 0, out);
      assert.match(out, /1 of 2 mutation\(s\) affected/);
      assert.match(out, /second fixture dies when SECOND is broken/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed keeps an odin: entry when a *_test.odin in its package changed', async () => {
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
      const { status, out } = await listChanged(dir, base);
      assert.equal(status, 0, out);
      assert.match(out, /1 of 2 mutation\(s\) affected/);
      assert.match(out, /second fixture dies when SECOND is broken/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test('--changed with no resolvable base fails rather than selecting nothing', async () => {
    // The fixture repo has no origin/master. Without MUTATION_BASE there is no diff
    // to take, and "nothing changed" would be a guess that exits 0.
    await withTree([entry()], {}, async (dir) => {
      const { status, out } = await runClean(dir, ['--changed']);
      assert.equal(status, 1, `--changed with no base did not fail:\n${out}`);
      assert.match(out, /no merge-base/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('an odin: build that leaves no executable is RED, never a stale one answering', async () => {
    // gateOdin builds to a fixed path, so the BASELINE leaves a passing executable
    // there. The mutant build below exits 0 and writes nothing. Two guards stand
    // between that and a false SURVIVED: removing the previous executable first, and
    // reading a missing one as RED. Without the first, the baseline's binary runs and
    // passes; without the second, the runner spawns a path that is not there and the
    // verdict names nothing about the build.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'odin build exited 0' })],
      {},
      async (dir) => {
        const odin = odinStub(dir, { mutant: null });
        const { status, out } = await runClean(dir, [], { ODIN: odin });
        assert.equal(status, 0, `a stale or missing odin: executable did not read as RED:\n${out}`);
        assert.match(out, /killed \(odin build exited 0\)/);
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
  });

  test('an odin: gate in a leak-checked package fails on a leak; one outside it does not', async () => {
    // The stand-in compiler builds a test that "leaks" on the mutant and prints what
    // core/testing prints for it only when built with FAIL_ON_BAD_MEMORY, as the real
    // runner does. pkg/a is on the tree's leak list, pkg/b is not.
    const leak = (pkg) =>
      entry({
        name: `${pkg} leak entry`,
        gate: `odin:${pkg}:main.t`,
        expect_detail: 'Memory failure in `main.t`',
      });
    await withTree([leak('pkg/a'), leak('pkg/b')], {}, async (dir) => {
      mkdirSync(join(dir, 'scripts'), { recursive: true });
      writeFileSync(
        join(dir, 'scripts', 'leak-checked.mk'),
        '# fixture\nLEAK_CHECKED_PKGS := pkg/x pkg/a\n',
      );
      execFileSync('git', ['add', '-A'], { cwd: dir });
      execFileSync('git', ['commit', '-qm', 'leak list'], { cwd: dir });
      // What core/testing prints for a leak under the define, as the built test.
      const leaky = join(dir, 'leaky.sh');
      writeFileSync(
        leaky,
        "#!/bin/sh\necho '[ERROR] Memory failure in `main.t` with 1 leak and 0 bad frees.'\nexit 1\n",
      );
      const odin = join(dir, 'odin-leak-stub.sh');
      writeFileSync(
        odin,
        '#!/bin/sh\nfail=\nfor a in "$@"; do case "$a" in\n' +
          '  -out:*) out="${a#-out:}" ;;\n' +
          '  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true) fail=1 ;;\n' +
          'esac; done\nmkdir -p "$(dirname "$out")"\n' +
          'if [ -n "$fail" ] && grep -q BROKEN fx/src.mjs; then cp "$(dirname "$0")/leaky.sh" "$out"\n' +
          `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
          'chmod +x "$out"\n',
      );
      chmodSync(odin, 0o755);
      const { status, out } = await runClean(dir, [], { ODIN: odin });
      assert.match(
        out,
        /pkg\/a leak entry\n\s+\.\.\. [\d.]+s killed \(\[ERROR\] Memory failure/,
        `a leak-checked package's gate was built without the leak define:\n${out}`,
      );
      assert.match(
        out,
        /pkg\/b leak entry\n\s+\.\.\. [\d.]+s SURVIVED/,
        `a package off the leak list was built with the leak define:\n${out}`,
      );
      assert.equal(status, 1, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('an odin: gate links native archives built from the source it is judging', async () => {
    // pkg/html's tests link the C shim's archive, which scripts/build-native-deps.sh
    // rebuilds when the .c is newer. `odin build` never does: without that step first, a
    // mutated shim is judged against the archive of the clean one (SURVIVED), and every
    // later odin: entry in the run against the mutant's. Here the "archive" is a copy of
    // the source the stand-in compiler reads.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'stub saw BROKEN' })],
      {},
      async (dir) => {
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
        const { status, out } = await runClean(dir, [], { ODIN: odin });
        assert.match(
          out,
          /killed \(\[ERROR\] stub saw BROKEN\)/,
          'the odin: gate linked a stale native archive',
        );
        assert.equal(status, 0, out);
      },
    );
  });

  test("an odin: gate reads past the memory tracker's [ERROR] lines to why the test died", async () => {
    // Under the leak define (a leak-checked package) a test that panics or crashes still
    // has allocations live, and core/testing lists each as an [ERROR] line — after the
    // [FATAL] line that says why, ahead of the "Signal caught:" summary. Read as the
    // first [ERROR], the detail was an allocation size, and both kinds of entry read
    // WRONG REASON (jar_uses_only_its_allocator's panic, the html shim's segfault).
    const TRACKER = '[ERROR] --- [t] <  87.40KiB/ 173.31KiB> < 116.36KiB> (   22/  304) :: main.t';
    const cases = [
      ['[FATAL] --- [c.odin:384:p()] panic: mem: panic allocator, .Alloc called', null],
      [
        '[FATAL] --- [t] Caught signal to stop test #0 main.t for: Segmentation_Fault.',
        ' - main.t \tSignal caught: Segmentation_Fault',
      ],
    ];
    for (const [fatal, summary] of cases) {
      const want = summary ? 'Signal caught: Segmentation_Fault' : 'panic allocator, .Alloc called';
      await withTree([entry({ gate: 'odin:pkg:main.t', expect_detail: want })], {}, async (dir) => {
        // The built test, as a file: the lines carry characters a shell line would eat.
        const died = join(dir, 'died.sh');
        writeFileSync(
          died,
          '#!/bin/sh\ncat <<"EOF"\n' +
            [fatal, TRACKER, summary ?? ''].join('\n') +
            '\nEOF\nexit 1\n',
        );
        const odin = join(dir, 'odin-died-stub.sh');
        writeFileSync(
          odin,
          '#!/bin/sh\nfor a in "$@"; do case "$a" in -out:*) out="${a#-out:}" ;; esac; done\n' +
            'mkdir -p "$(dirname "$out")"\n' +
            'if grep -q BROKEN "$(dirname "$0")/fx/src.mjs"; then cp "$(dirname "$0")/died.sh" "$out"\n' +
            `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
            'chmod +x "$out"\n',
        );
        chmodSync(odin, 0o755);
        const { status, out } = await runClean(dir, [], { ODIN: odin });
        // Read as why, the tracker's line gave WRONG REASON with it as the got: line.
        assert.match(
          out,
          /\.\.\. [\d.]+s killed \(/,
          `the tracker's line was read as why the test died:\n${out}`,
        );
        assert.equal(status, 0, out);
      });
    }
  });

  test('an odin: gate reports a runtime assertion by its [FATAL] line', async () => {
    // An Odin assert that fires in a test prints "[FATAL] … runtime assertion: <message>"
    // and no [ERROR] line. Without the [FATAL] line the only detail was "odin test exited
    // 1", which any failure prints, so an entry pinned on an assert recorded nothing.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'runtime assertion: stub saw BROKEN' })],
      {},
      async (dir) => {
        const odin = join(dir, 'odin-fatal-stub.sh');
        writeFileSync(
          odin,
          '#!/bin/sh\nfor a in "$@"; do case "$a" in -out:*) out="${a#-out:}" ;; esac; done\n' +
            'mkdir -p "$(dirname "$out")"\n' +
            'if grep -q BROKEN "$(dirname "$0")/fx/src.mjs"; then\n' +
            `  printf '%s\\n' '#!/bin/sh' 'echo "[FATAL] --- [t.odin:1:p()] runtime assertion: stub saw BROKEN"; exit 1' > "$out"\n` +
            `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
            'chmod +x "$out"\n',
        );
        chmodSync(odin, 0o755);
        const { status, out } = await runClean(dir, [], { ODIN: odin });
        assert.match(
          out,
          /killed \(\[FATAL\].*runtime assertion: stub saw BROKEN\)/,
          'the odin: gate did not surface the [FATAL] line',
        );
        assert.equal(status, 0, out);
      },
    );
  });

  test('an odin: gate reports a caught signal by its summary, not the [FATAL] line before it', async () => {
    // A caught signal prints "[FATAL] … Caught signal to stop test …" ahead of the summary's
    // "Signal caught: <signal>", which entries record; [FATAL] is only the fallback.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'Signal caught: Segmentation_Fault' })],
      {},
      async (dir) => {
        const odin = join(dir, 'odin-signal-stub.sh');
        writeFileSync(
          odin,
          '#!/bin/sh\nfor a in "$@"; do case "$a" in -out:*) out="${a#-out:}" ;; esac; done\n' +
            'mkdir -p "$(dirname "$out")"\n' +
            'if grep -q BROKEN "$(dirname "$0")/fx/src.mjs"; then\n' +
            `  printf '%s\\n' '#!/bin/sh' 'echo "[FATAL] --- Caught signal to stop test #0"' 'echo " - main.t Signal caught: Segmentation_Fault"; exit 1' > "$out"\n` +
            `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
            'chmod +x "$out"\n',
        );
        chmodSync(odin, 0o755);
        const { status, out } = await runClean(dir, [], { ODIN: odin });
        assert.match(
          out,
          /killed \(- main\.t Signal caught: Segmentation_Fault\)/,
          'the [FATAL] line shadowed the signal summary',
        );
        assert.equal(status, 0, out);
      },
    );
  });

  test('a run that mutated a C source leaves the native archives built from the restored one', async () => {
    // An odin:-only run never builds bin/lava at the end, so nothing else would rebuild
    // the archive the last odin: gate built from a mutant: a bare `odin test pkg/html`
    // afterwards would link it. Here the "archive" is a copy of the C source.
    await withTree(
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
      async (dir) => {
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
        const { status, out } = await runClean(dir, [], { ODIN: odin });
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

  test('mutant builds get MUTATION_OPT; the restore build gets the caller’s level', async () => {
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
      const { status, out } = await runClean(dir);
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

  test('an entry that names its test is killed by that test alone', async () => {
    await withTree([entry({ test: 'value is expected' })], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(status, 0, out);
      assert.match(out, /baseline node-test:fx\/gate\.test\.mjs#value is expected \.\.\. green/);
      assert.match(out, /killed/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('naming a test the mutation does not break is SURVIVED, even if another test goes red', async () => {
    // The whole point of narrowing: the mutation breaks `value is expected`, but the
    // entry claims `other is untouched` pins it. Run whole-file, the gate goes red
    // and the entry would be judged on its expect_detail; narrowed, the named test
    // still passes, and that is the honest answer about the named test.
    await withTree([entry({ test: 'other is untouched', expect_detail: '' })], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(status, 1, out);
      assert.match(out, /SURVIVED/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a test name that matches nothing is a red baseline, not a pass', async () => {
    // node --test exits 0 when the name pattern matches no test, so without the
    // explicit "did it run" check a typo here is a green baseline and then SURVIVED
    // for a mutation nothing ever looked at — or, with a renamed test, silently so.
    await withTree([entry({ test: 'value is expcted' })], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(status, 1, out);
      assert.match(out, /already failing before any mutation/);
      assert.match(out, /did not run/);
      assert.doesNotMatch(out, /killed|SURVIVED/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a test name is a literal, not a pattern', async () => {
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
    await withTree([entry({ test: 'a.c' })], { gate }, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(
        status,
        1,
        `a test name matched as a pattern, so another test killed the entry:\n${out}`,
      );
      assert.match(out, /SURVIVED/);
      assert.doesNotMatch(out, /killed/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('`test` on a gate that is not node-test: is refused', async () => {
    await withTree([entry({ gate: 'make:gate', test: 'value is expected' })], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(status, 1, out);
      assert.match(out, /names a "test" but its gate is not node-test:/);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });
});
