// The mutation gate's timeout tests: how long a gate may run before it is killed.
//
// They live apart from run-mutations.test.mjs on purpose. Every manifest entry gated
// on that file runs it whole, once per entry plus once for its baseline, so a slow
// case there is paid per entry. Measured when the split was made (008f478), with
// eight entries gated on it: those eight took 164.5 s of one full
// `make test-mutation` before the split and 61.1 s after (Larva environment,
// 4 cores, Node 24, one run each). Entries that pin the timeout logic name THIS
// file as their gate.
//
// The file used to wait out real bounds — a 3 s gate timeout, the 5 s hang floor
// twice, a 7 s slow kill and an 8 s factor-scaled bound — and was 31.1 s of the
// 31.7 s `make check-js` (node --test on this file alone, 16 cores, one run). The
// bound is arithmetic, so it is checked here as arithmetic, in-process, against
// the production constants (scripts/lib/hang-bound.mjs). What only a real run can
// show stays a real run, made short: the process-group kill, and that the runner
// feeds the bound a RUN-only baseline. Those inject a small hang floor through
// MUTATION_HANG_FLOOR_MS, which nothing but these tests sets.

import test, { describe } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  SOURCE,
  ODIN_PASS,
  run,
  runClean,
  entry,
  sourceOf,
  withTree,
  odinStub,
} from './lib/run-mutations-fixture.mjs';
import { HANG_FACTOR, HANG_FLOOR_MS, entryTimeoutMs, hangFloor } from './lib/hang-bound.mjs';

const DEFAULT_MS = 120_000;
const hang = (over = {}) => ({ expect_detail: 'timed out', timeout_ms: 60_000, ...over });

test('the hang bound defaults are the documented 5 s floor and 20x factor', () => {
  // The one place the production values are read: every case below that injects a
  // smaller floor relies on this one to keep the default honest.
  assert.equal(HANG_FLOOR_MS, 5_000, 'the hang floor is no longer 5 s');
  assert.equal(HANG_FACTOR, 20, 'the hang factor is no longer 20');
});

test('a hang pin is cut at the floor when its baseline is fast, not at its full timeout_ms', () => {
  // The entry records 60 s; a healthy run took 30 ms, so 20 x 30 ms is under the
  // floor and the floor wins. A floor near the baseline would time out a mutant
  // that was about to PASS and report a test that pins nothing as killed.
  assert.equal(
    entryTimeoutMs(hang(), 30, { defaultMs: DEFAULT_MS }),
    5_000,
    'a fast-baseline hang pin was not cut at the 5 s floor',
  );
});

test('a hang pin whose baseline is slow is cut at HANG_FACTOR times it, not the floor', () => {
  // Here a healthy run takes 400 ms, so the bound must be 20 x 400 ms — a factor of
  // 1 would cut it at the floor and time out a mutant a slower runner might have
  // been about to pass.
  assert.equal(
    entryTimeoutMs(hang(), 400, { defaultMs: DEFAULT_MS }),
    8_000,
    'a 400 ms baseline did not scale the hang bound to 20x',
  );
  // …and never past what the entry recorded.
  assert.equal(entryTimeoutMs(hang({ timeout_ms: 6_000 }), 400, { defaultMs: DEFAULT_MS }), 6_000);
});

test('an entry with timeout_ms but a non-timeout reason keeps its full bound', () => {
  // A slow kill, not a hang: the mutant takes longer than the floor and then fails
  // for the reason the entry records. Shortening its bound would replace that
  // assertion with a timeout and report WRONG REASON for a mutation that works.
  assert.equal(
    entryTimeoutMs(hang({ expect_detail: 'THE-SLOW-REASON' }), 30, { defaultMs: DEFAULT_MS }),
    60_000,
    'a slow kill was given the shortened hang bound',
  );
  // An array reason counts as a hang when any alternative is the timeout.
  assert.equal(
    entryTimeoutMs(hang({ expect_detail: ['RangeError', 'timed out'] }), 30, {
      defaultMs: DEFAULT_MS,
    }),
    5_000,
  );
});

test('an entry without timeout_ms, or with no baseline yet, keeps its own bound', () => {
  assert.equal(
    entryTimeoutMs({ expect_detail: 'timed out' }, 30, { defaultMs: DEFAULT_MS }),
    DEFAULT_MS,
  );
  assert.equal(entryTimeoutMs(hang(), undefined, { defaultMs: DEFAULT_MS }), 60_000);
  // Only a positive integer is a bound: a fractional or non-positive manifest value
  // falls back rather than killing the gate at once or never.
  for (const bad of [1.5, 0, -1, '60000']) {
    assert.equal(
      entryTimeoutMs(hang({ timeout_ms: bad }), 30, { defaultMs: DEFAULT_MS }),
      DEFAULT_MS,
    );
  }
});

test('hangFloor is the 5 s default unless MUTATION_HANG_FLOOR_MS is a positive integer', () => {
  assert.equal(hangFloor({}), 5_000, 'an unset MUTATION_HANG_FLOOR_MS is not the 5 s floor');
  assert.equal(hangFloor({ MUTATION_HANG_FLOOR_MS: '300' }), 300);
  // Anything else falls back rather than reading as 0 (an immediate kill) or NaN.
  for (const bad of ['', '0', '-5', 'NaN', 'x', '2.5']) {
    assert.equal(
      hangFloor({ MUTATION_HANG_FLOOR_MS: bad }),
      5_000,
      `MUTATION_HANG_FLOOR_MS=${JSON.stringify(bad)} was taken as a floor`,
    );
  }
});

test('the injected floor replaces the default and still loses to a larger scaled bound', () => {
  const opts = { defaultMs: DEFAULT_MS, floorMs: 200 };
  assert.equal(entryTimeoutMs(hang(), 5, opts), 200);
  assert.equal(entryTimeoutMs(hang(), 50, opts), 1_000);
});

// --- through the runner: what arithmetic cannot show --------------------------------

// These run at once: each is a runner subprocess in its own throwaway tree.
describe('through the runner', { concurrency: true }, () => {
  test('a gate that hangs is RED with a timeout verdict, not a hang', async () => {
    // Several manifest entries deliberately reintroduce a spin, because the bug class
    // they pin is "a global regex replace never terminates". Without a bound here the
    // gate ran until the allocator gave up — 6.2 GB and climbing locally, 3m16s in CI
    // — and a SIGKILL under a memory cap produced no error line at all, so the verdict
    // degraded to WRONG REASON naming nothing about memory.
    //
    // capture() kills the whole process group (killing the gate alone leaves a node
    // --test worker spinning). Assert no orphan.
    //
    // It is also the one case where a NON-odin gate's baseline must reach the bound:
    // node-test reports no run-only time, so the runner falls back to the wall time of
    // the baseline. 20 x a node --test baseline (a few hundred ms) is a few seconds,
    // long enough for the worker to be spinning when the group is killed; without a
    // recorded baseline the entry would wait its whole 15 s.
    await withTree(
      [
        entry({
          gate: 'node-test:fx/hang.test.mjs',
          expect_detail: 'timed out',
          timeout_ms: 15_000,
        }),
      ],
      {},
      async (dir) => {
        const hangPath = join(dir, 'fx', 'hang.test.mjs');
        writeFileSync(
          hangPath,
          // Green when VALUE is intact, spins when it is not — the shape of the real
          // entries, without the multi-GB appetite.
          "import { VALUE } from './src.mjs';\n" + "if (VALUE !== 'expected') { for (;;) {} }\n",
        );
        // Uncapped: in a capped scope the runner also stops the scope on a timeout, which
        // reaches the worker without the group kill this case pins (a machine without a
        // user systemd has only the group kill). The scope's reach is
        // run-mutations.cap.test.mjs's.
        const { status, out } = await run(dir, [], {
          MUTATION_HANG_FLOOR_MS: '300',
          MUTATION_MEMORY_MAX: 'off',
        });
        assert.match(out, /killed/);
        const ms = Number(/timed out after (\d+)ms/.exec(out)?.[1]);
        assert.ok(
          ms >= 300 && ms < 15_000,
          `a node-test hang pin was cut at ${ms}ms — its baseline did not reach the bound`,
        );
        assert.equal(status, 0);
        assert.equal(sourceOf(dir), SOURCE);
        // No worker still executing THIS hang fixture (process-group kill).
        // Scope to hangPath so leftovers from earlier runs do not false-positive.
        const ps = spawnSync('ps', ['-eo', 'pid=,args='], { encoding: 'utf8' });
        const survivors = (ps.stdout ?? '').split('\n').filter((l) => l.includes(hangPath));
        // Reap them before failing: under the recorded mutation that removes the group
        // kill, each run would otherwise leave a worker spinning a core indefinitely.
        for (const l of survivors) {
          try {
            process.kill(Number(l.trim().split(/\s+/)[0]), 'SIGKILL');
          } catch {
            // already gone
          }
        }
        assert.equal(survivors.length, 0, `orphan hang process(es):\n${survivors.join('\n')}`);
      },
    );
  });

  // The case below drives an `odin:` gate through a stub compiler (ODIN=), since
  // gateOdin is the only gate that reports a run-only time and so the only place the
  // bound's build/run split can be seen.

  test('an odin: hang bound scales with the test run, not with the compile', async () => {
    // The build takes 0.5 s and the run is instant. Charging the build to the baseline
    // would make the bound 20 x ~0.5 s, capped here at the entry's 5 s; the run alone
    // keeps it at the (injected) 300 ms floor.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'timed out', timeout_ms: 5_000 })],
      {},
      async (dir) => {
        const odin = odinStub(dir, { green: ODIN_PASS, mutant: 'exec sleep 600', buildDelay: 0.5 });
        const { status, out } = await runClean(dir, [], {
          ODIN: odin,
          MUTATION_HANG_FLOOR_MS: '300',
        });
        assert.equal(status, 0, out);
        assert.match(out, /killed/);
        const ms = Number(/timed out after (\d+)ms/.exec(out)?.[1]);
        // At least the floor; well under the 5 s a compile-charged baseline reaches
        // (an instant run times 20 stays near the floor even on a loaded runner).
        assert.ok(
          ms >= 300 && ms < 5_000,
          `the odin: hang bound was ${ms}ms — the compile was charged to the baseline`,
        );
        assert.equal(sourceOf(dir), SOURCE);
      },
    );
  });

  test('an odin: hang bound is 20x the measured run, not the floor', async () => {
    // The healthy run sleeps 100 ms, so the bound must be about 20 x 100 ms: a
    // baseline recorded as anything but the measured run (0, or nothing) leaves the
    // 300 ms floor, which would cut a slow mutant that was about to pass.
    await withTree(
      [entry({ gate: 'odin:pkg:main.t', expect_detail: 'timed out', timeout_ms: 5_000 })],
      {},
      async (dir) => {
        const odin = odinStub(dir, { green: `sleep 0.1; ${ODIN_PASS}`, mutant: 'exec sleep 600' });
        const { status, out } = await runClean(dir, [], {
          ODIN: odin,
          MUTATION_HANG_FLOOR_MS: '300',
        });
        assert.equal(status, 0, out);
        const ms = Number(/timed out after (\d+)ms/.exec(out)?.[1]);
        assert.ok(
          ms >= 2_000 && ms < 5_000,
          `the hang bound was ${ms}ms, not 20x the measured 100 ms run`,
        );
      },
    );
  });

  test('the runner states the hang floor it applies, the 5 s default unless injected', async () => {
    // The production floor is the lib's (hangFloor), and nothing but these tests sets
    // MUTATION_HANG_FLOOR_MS; the header line makes the floor in force observable
    // without waiting it out.
    await withTree([entry()], {}, async (dir) => {
      const { status, out } = await runClean(dir);
      assert.equal(status, 0, out);
      assert.match(out, /hang floor 5000ms/, 'the runner did not apply the 5 s hang floor');
      const injected = await runClean(dir, [], { MUTATION_HANG_FLOOR_MS: '300' });
      assert.match(injected.out, /hang floor 300ms/);
    });
  });
});
