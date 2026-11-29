// The mutation gate's memory cap (scripts/lib/mutation-cap.mjs): what a gate that grows
// past it is scored as, and what a machine without a user systemd gets.
//
// Apart from run-mutations.test.mjs for the reason the hang and signal tests are:
// every entry gated on that file runs it whole.
//
// The cap-kill cases need a working `systemd-run --user --scope`; where the probe says
// there is none they skip, and say so in the skip reason. The uncapped path does not
// need one: it is driven with a stand-in systemd-run that refuses.

import test, { describe } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  runClean,
  entry,
  sourceOf,
  SOURCE,
  withTree,
  odinStub,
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

// The mutant "test": a node that allocates, page by page, up to 512 MiB and then waits.
// Under a 64M cap it is killed in its first few allocations. Uncapped it stops at
// 512 MiB and hangs into the entry's timeout, so a broken cap reads as "timed out",
// never as a runaway on the machine running the tests.
const GROWS =
  `exec "${process.execPath}" -e "const a=[];` +
  `for(let i=0;i<512;i++)a.push(Buffer.alloc(1<<20,1));setTimeout(()=>{},1e9)"`;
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

describe('a capped run', { concurrency: true, skip: NO_SCOPE }, () => {
  test('a gate that grows past the cap is reported as killed by the memory cap', async () => {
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

  test('a cap kill is WRONG REASON for an entry that records a timeout', async () => {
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
    const bin = join(dir, 'nosystemd');
    mkdirSync(bin);
    writeFileSync(
      join(bin, 'systemd-run'),
      '#!/bin/sh\necho "Failed to connect to bus: No medium found" >&2\nexit 1\n',
    );
    chmodSync(join(bin, 'systemd-run'), 0o755);
    // The default cap, which the fixture otherwise turns off.
    const { status, out } = await runClean(dir, [], {
      PATH: `${bin}:${process.env.PATH}`,
      MUTATION_MEMORY_MAX: '',
    });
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
