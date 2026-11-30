// The mutation gate's memory cap (scripts/lib/mutation-cap.mjs): what a gate that grows
// past it is scored as, and what a machine without a user systemd gets.
//
// Apart from run-mutations.test.mjs for the reason the hang and signal tests are:
// every entry gated on that file runs it whole.
//
// The default suite never makes the kernel kill anything: the verdict, the header, the
// cap reaching the gate's scope, the scope being reset and the no-systemd fallback are
// driven through fakeSystemd (lib/run-mutations-fixture.mjs), which answers the runner on
// the channels a real scope does — the gate's death by SIGKILL and the scope's Result as
// `systemctl show` reports it. Each real cgroup OOM kill is a kernel OOM event (the
// desktop warns about low memory), and every `make check-js` ran two.
// The fakes take only the exact argv the runner needs (fakeSystemd's comment), so a
// misspelt property, a unit without .scope or a dropped --scope fails here too; whether
// real systemd still reads that argv the same way is checked only by the real-scope
// cases below and the opt-in `make test-mutation-cap`.
//
// The real-kernel cases stay, opt-in: MUTATION_REAL_CAP_TESTS=1, or `make
// test-mutation-cap`. They skip, and say why, otherwise — and also where a capped scope
// cannot be made. The escape case needs a real scope but kills nothing by OOM, so it runs
// wherever the probe passes.

import test, { describe } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import {
  runClean,
  entry,
  sourceOf,
  SOURCE,
  withTree,
  odinStub,
  fakeSystemd,
  OOM_KILL,
} from './lib/run-mutations-fixture.mjs';
import {
  CAP_KILLED,
  DEFAULT_MEMORY_MAX,
  capKillRecorded,
  memoryMax,
  probeScope,
} from './lib/mutation-cap.mjs';

const PROBE = process.platform === 'linux' ? probeScope() : { ok: false, why: 'not Linux' };
const NO_SCOPE = PROBE.ok ? false : `systemd-run --user --scope does not work here: ${PROBE.why}`;
const NO_REAL_OOM =
  process.env.MUTATION_REAL_CAP_TESTS === '1'
    ? NO_SCOPE
    : 'real cgroup OOM kills are opt-in: MUTATION_REAL_CAP_TESTS=1 or make test-mutation-cap';

// The mutant "test": a node that allocates, page by page, up to 512 MiB and then waits.
// Under a 64M cap it is killed in its first few allocations. Uncapped it stops at
// 512 MiB and hangs into the entry's timeout, so a broken cap reads as "timed out",
// never as a runaway on the machine running the tests.
const GROWS =
  `exec "${process.execPath}" -e "const a=[];` +
  `for(let i=0;i<512;i++)a.push(Buffer.alloc(1<<20,1));setTimeout(()=>{},1e9)"`;
// Alive and not a zombie (a killed orphan is reaped by init, not instantly). Polls: a
// process's end has no event to wait on from outside its parent.
function alive(pid) {
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2)[0] !== 'Z';
  } catch {
    return false;
  }
}
async function goneWithin(pid, ms) {
  for (let t = 0; t < ms; t += 20) {
    if (!alive(pid)) return true;
    await sleep(20);
  }
  return !alive(pid);
}

const grows = (over = {}) =>
  entry({ gate: 'odin:pkg:main.t', expect_detail: 'memory cap', timeout_ms: 20_000, ...over });

test('MUTATION_MEMORY_MAX: unset is the 8G default, off is no cap, a size is taken, a typo throws', () => {
  assert.equal(DEFAULT_MEMORY_MAX, '8G');
  assert.equal(memoryMax({}), '8G');
  assert.equal(memoryMax({ MUTATION_MEMORY_MAX: '' }), '8G');
  assert.equal(memoryMax({ MUTATION_MEMORY_MAX: 'off' }), null);
  assert.equal(memoryMax({ MUTATION_MEMORY_MAX: '512M' }), '512M');
  for (const bad of ['8 G', '0', '-1G', '8GB', '1e9', 'none']) {
    assert.throws(() => memoryMax({ MUTATION_MEMORY_MAX: bad }), /MUTATION_MEMORY_MAX/, bad);
  }
});

test('a cap kill satisfies only an expect_detail that names the memory cap', () => {
  const detail = `gate ${CAP_KILLED} (MemoryMax=64M)`;
  assert.ok(capKillRecorded('memory cap', detail));
  assert.ok(capKillRecorded(['timed out', 'killed by the memory cap'], detail));
  // Each of these is a substring of the detail, or the visible opt-out: none says cap.
  for (const other of ['', 'killed', 'gate', ['timed out', 'killed']]) {
    assert.ok(!capKillRecorded(other, detail), `${JSON.stringify(other)} accepted a cap kill`);
  }
});

describe('a capped run (fake systemd)', { concurrency: true }, () => {
  test('a gate the cap kills is reported as killed by the memory cap, and its scope reset', async () => {
    await withTree([grows()], {}, async (dir) => {
      const sd = fakeSystemd(dir);
      const odin = odinStub(dir, { mutant: OOM_KILL });
      const { status, out } = await runClean(dir, [], {
        ...sd.env,
        ODIN: odin,
        MUTATION_MEMORY_MAX: '64M',
      });
      assert.match(out, /memory cap 64M per gate/, 'the header did not state the cap');
      // The cap reached every gate process: each went through systemd-run with it.
      const runs = readFileSync(join(sd.dir, 'systemd-run.log'), 'utf8').trim().split('\n');
      const gates = runs.filter((l) => !l.includes('lava-mutation-probe-'));
      assert.ok(gates.length >= 4, `want the gates' builds and runs scoped:\n${runs.join('\n')}`);
      for (const l of gates) {
        assert.match(
          l,
          /--unit=lava-mutation-\d+-\d+ -p MemoryMax=64M -p MemorySwapMax=0 --/,
          'a gate ran without the cap',
        );
      }
      assert.match(
        out,
        /killed \(gate killed by the memory cap \(MemoryMax=64M\)\)/,
        `a cap kill was not reported as one:\n${out}`,
      );
      // The failed scope the kill leaves is reset, by its own name.
      const ctl = readFileSync(join(sd.dir, 'systemctl.log'), 'utf8');
      assert.match(
        ctl,
        /--user reset-failed lava-mutation-\d+-\d+\.scope/,
        'the cap-killed scope was left failed',
      );
      assert.deepEqual(
        readdirSync(sd.dir).filter((f) => f.endsWith('.oom')),
        [],
        'a failed scope was left',
      );
      assert.equal(status, 0, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a cap kill is WRONG REASON for an entry that records a timeout', async () => {
    // What the runner read it as before the cap had a verdict of its own: an outside
    // SIGKILL was "timed out", which every hang pin records.
    await withTree([grows({ expect_detail: 'timed out' })], {}, async (dir) => {
      const sd = fakeSystemd(dir);
      const odin = odinStub(dir, { mutant: OOM_KILL });
      const { status, out } = await runClean(dir, [], {
        ...sd.env,
        ODIN: odin,
        MUTATION_MEMORY_MAX: '64M',
      });
      assert.match(out, /WRONG REASON/, `a cap kill counted as a timeout:\n${out}`);
      assert.match(out, /got: gate killed by the memory cap/);
      assert.equal(status, 1, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a cap kill does not satisfy an expect_detail that is only a substring of its detail', async () => {
    // "killed" is in "gate killed by the memory cap": matched as text it would score a
    // runaway mutant as killed as recorded. Only an entry that names the cap takes it.
    await withTree([grows({ expect_detail: 'killed' })], {}, async (dir) => {
      const sd = fakeSystemd(dir);
      const odin = odinStub(dir, { mutant: OOM_KILL });
      const { status, out } = await runClean(dir, [], {
        ...sd.env,
        ODIN: odin,
        MUTATION_MEMORY_MAX: '64M',
      });
      assert.match(out, /WRONG REASON/, `a cap kill satisfied "killed":\n${out}`);
      assert.equal(status, 1, out);
    });
  });
});

describe('a capped run (real scope, no OOM)', { concurrency: true, skip: NO_SCOPE }, () => {
  test("a timed-out gate's process that left its group is stopped with the scope", async () => {
    // The group kill misses a process the gate started in a session of its own; the
    // scope holds it anyway. The mutant "test" starts one, records its pid and hangs.
    const mark = join(tmpdir(), `lava-cap-escape-${process.pid}-${Date.now()}`);
    const ESCAPES = 'setsid sleep 600 & echo $! > "$MARK"; exec sleep 600';
    try {
      await withTree(
        [grows({ expect_detail: 'timed out', timeout_ms: 15_000 })],
        {},
        async (dir) => {
          const odin = odinStub(dir, { mutant: ESCAPES });
          const { status, out } = await runClean(dir, [], {
            ODIN: odin,
            MARK: mark,
            MUTATION_MEMORY_MAX: '512M',
            MUTATION_HANG_FLOOR_MS: '300',
          });
          assert.match(out, /killed \(gate timed out/, out);
          const pid = Number(readFileSync(mark, 'utf8'));
          const gone = await goneWithin(pid, 2_000);
          if (!gone) process.kill(pid, 'SIGKILL');
          assert.ok(gone, `a process that left the timed-out gate's group outlived it:\n${out}`);
          assert.equal(status, 0, out);
        },
      );
    } finally {
      rmSync(mark, { force: true });
    }
  });
});

describe('a capped run (real kernel OOM kills)', { concurrency: true, skip: NO_REAL_OOM }, () => {
  test('a gate that grows past a real cap is reported as killed by the memory cap', async () => {
    await withTree([grows()], {}, async (dir) => {
      const odin = odinStub(dir, { mutant: GROWS });
      const { status, out } = await runClean(dir, [], { ODIN: odin, MUTATION_MEMORY_MAX: '64M' });
      assert.match(out, /memory cap 64M per gate/, 'the header did not state the cap');
      assert.match(
        out,
        /killed \(gate killed by the memory cap \(MemoryMax=64M\)\)/,
        `a cap kill was not reported as one:\n${out}`,
      );
      assert.equal(status, 0, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });

  test('a real cap kill is WRONG REASON for an entry that records a timeout', async () => {
    // What the runner read it as before the cap had a verdict of its own: an outside
    // SIGKILL was "timed out", which every hang pin records.
    await withTree([grows({ expect_detail: 'timed out' })], {}, async (dir) => {
      const odin = odinStub(dir, { mutant: GROWS });
      const { status, out } = await runClean(dir, [], { ODIN: odin, MUTATION_MEMORY_MAX: '64M' });
      assert.match(out, /WRONG REASON/, `a cap kill counted as a timeout:\n${out}`);
      assert.match(out, /got: gate killed by the memory cap/);
      assert.equal(status, 1, out);
      assert.equal(sourceOf(dir), SOURCE);
    });
  });
});

test('without a working systemd-run the run goes on uncapped and says so once', async () => {
  await withTree([entry()], {}, async (dir) => {
    // A stand-in that fails the way a machine without a user manager does.
    const sd = fakeSystemd(dir, { fail: true });
    // The default cap, which the fixture otherwise turns off.
    const { status, out } = await runClean(dir, [], { ...sd.env, MUTATION_MEMORY_MAX: '' });
    const said = out.split('\n').filter((l) => l.includes('no memory cap —'));
    assert.equal(said.length, 1, `want one line saying the run is uncapped:\n${out}`);
    assert.match(said[0], /Failed to connect to bus/);
    assert.match(out, /mutation gate ok: 1\/1/, `a missing systemd failed the run:\n${out}`);
    assert.equal(status, 0, out);
  });
});

test('MUTATION_MEMORY_MAX=off runs uncapped without probing', async () => {
  await withTree([entry()], {}, async (dir) => {
    const { status, out } = await runClean(dir, [], { MUTATION_MEMORY_MAX: 'off' });
    assert.match(out, /, no memory cap\n/);
    assert.doesNotMatch(out, /no memory cap —/, 'off still probed');
    assert.equal(status, 0, out);
  });
});

test('a malformed MUTATION_MEMORY_MAX stops the run before any gate', async () => {
  await withTree([entry()], {}, async (dir) => {
    const { status, out } = await runClean(dir, [], { MUTATION_MEMORY_MAX: '8GB' });
    assert.equal(status, 1, out);
    assert.match(out, /MUTATION_MEMORY_MAX=8GB: want a size/);
    assert.doesNotMatch(out, /baseline/);
  });
});
