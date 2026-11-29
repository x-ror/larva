// The memory cap the mutation gate (scripts/run-mutations.mjs) puts on every gate it
// runs.
//
// The runner bounds a gate's TIME (the hang bound) but nothing bounded its memory, and
// a mutant that reintroduces a runaway loop grows as fast as it spins: one worker's
// looping mutant reached 18.8 GB and the kernel's OOM killer took the editor that
// launched it, not the gate. A cgroup cap confines that to the gate. Each gate's process
// tree runs in its own transient scope:
//
//   systemd-run --user --scope -q --unit=<unit> -p MemoryMax=<cap> -p MemorySwapMax=0 -- <gate>
//
// NOT `ulimit -v`: that caps address space, and JSC and Node reserve tens of GB of it
// up front, so any cap low enough to matter refuses a healthy gate at startup.
// MemorySwapMax=0, or the cap only moves the growth into swap.
//
// systemd-run execs the gate in place, so the pid the runner spawned is the gate and it
// keeps the process group the runner gave it: the timeout and signal paths kill that
// group as before, and stop the scope as well, which also reaches anything that left
// the group.
//
// A gate the cap killed is its own verdict. The scope's Result reads `oom-kill` after
// the kernel killed a process in it (systemd 259, measured here: a node allocating past
// MemoryMax=64M leaves the scope loaded, failed, Result=oom-kill until reset-failed; a
// scope whose processes exit normally reads Result=success and is collected). Read
// as the runner used to read any outside SIGKILL, a cap kill was "timed out", which
// every hang pin records — a runaway mutant would have scored as the hang it was not.
//
// Where `systemd-run --user --scope` does not work (no user manager: a container, some
// CI runners), the gates run uncapped and the runner says so once. A missing systemd is
// not a reason to fail the run: the cap protects the machine, not the verdict.

import { spawnSync } from 'node:child_process';

export const DEFAULT_MEMORY_MAX = '8G';

// The detail a cap-killed gate reports, and the text an entry must record to accept it.
export const CAP_KILLED = 'killed by the memory cap';
const CAP_WORDS = 'memory cap';

/**
 * The cap from MUTATION_MEMORY_MAX: unset or empty is DEFAULT_MEMORY_MAX, `off` is no
 * cap, anything else must be what systemd's MemoryMax= takes as a byte size
 * (`<digits>[K|M|G|T]`). A typo throws rather than falling back: a cap the caller
 * believes is set and is not is worse than a refused run.
 * @param {NodeJS.ProcessEnv} env
 * @returns {string|null} the MemoryMax= value, or null for `off`
 */
export function memoryMax(env) {
  const raw = env.MUTATION_MEMORY_MAX;
  if (raw === undefined || raw === '') return DEFAULT_MEMORY_MAX;
  if (raw === 'off') return null;
  if (/^[1-9]\d*[KMGT]?$/.test(raw)) return raw;
  throw new Error(`MUTATION_MEMORY_MAX=${raw}: want a size such as 8G or 512M, or off`);
}

/**
 * Whether a capped scope can be made here: one throwaway `true` under the same
 * properties the gates get. Anything but exit 0 (no systemd-run, no user manager, no
 * memory controller delegated) is `false`, with what it printed.
 * @returns {{ok: true} | {ok: false, why: string}}
 */
export function probeScope(bin = 'systemd-run') {
  const r = spawnSync(bin, [...scopeArgs('lava-mutation-probe-' + process.pid, '64M'), 'true'], {
    encoding: 'utf8',
    timeout: 10_000,
  });
  if (r.status === 0) return { ok: true };
  const said =
    (r.error?.message ?? `${r.stderr ?? ''}`.trim().split('\n')[0]) || `exit ${r.status}`;
  return { ok: false, why: said };
}

/** systemd-run's arguments up to and including `--`; the gate's argv follows. */
export function scopeArgs(unit, max) {
  return [
    '--user',
    '--scope',
    '-q',
    `--unit=${unit}`,
    '-p',
    `MemoryMax=${max}`,
    '-p',
    'MemorySwapMax=0',
    '--',
  ];
}

/**
 * Did the cap kill something in `unit`'s scope? Resets the failed scope it leaves, so a
 * run does not pile failed units up in the user manager.
 */
export function scopeOomKilled(unit) {
  const r = spawnSync('systemctl', ['--user', 'show', '-p', 'Result', '--value', `${unit}.scope`], {
    encoding: 'utf8',
    timeout: 10_000,
  });
  if (r.status !== 0 || r.stdout.trim() !== 'oom-kill') return false;
  spawnSync('systemctl', ['--user', 'reset-failed', `${unit}.scope`], { timeout: 10_000 });
  return true;
}

/** Kill whatever is left in `unit`'s scope; best effort, the scope may be gone. */
export function stopScope(unit) {
  spawnSync('systemctl', ['--user', 'kill', '-s', 'SIGKILL', `${unit}.scope`], {
    stdio: 'ignore',
    timeout: 10_000,
  });
}

/**
 * Whether a cap-killed gate counts as killed as recorded: only when the alternative
 * that matches names the memory cap. A cap kill says the mutant grew, not which
 * assertion caught it, so an entry recording anything else (a bare "killed", "", a
 * test's message) must not be satisfied by it.
 * @param {string|string[]} expect  the entry's expect_detail
 * @param {string} detail           the gate's detail
 */
export function capKillRecorded(expect, detail) {
  const alts = typeof expect === 'string' ? [expect] : expect;
  return alts.some((s) => s.includes(CAP_WORDS) && detail.includes(s));
}
