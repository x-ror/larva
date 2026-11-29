// How long the mutation gate (scripts/run-mutations.mjs) lets one mutant's gate run.
//
// Split out of the runner so the arithmetic can be tested in-process: the runner is a
// CLI with its whole run at module top level, so before this every case of
// run-mutations.hang.test.mjs had to spawn it and wait the bound out for real —
// 31.1 s of a 31.7 s `make check-js` (16 cores, one run).
//
// A hang pin is killed BY its timeout, so its timeout is its cost: eleven of them
// waited out 30 s each, about half of a full run (measured: 656 s for 134 entries,
// 4 cores). The gate's own green baseline says how long a healthy run takes, so a
// mutant that has not finished in HANG_FACTOR times that is spinning, and waiting
// the rest of the recorded bound proves nothing more.
//
// Only for entries that RECORD a timeout as their reason (`expect_detail` accepts
// "timed out"). An entry with `timeout_ms` and some other recorded reason is a slow
// kill, not a hang — cutting it short would turn its assertion into a timeout and
// the verdict into WRONG REASON. And never below HANG_FLOOR_MS: a bound close to
// the baseline would time out a mutant that was about to PASS, and report a test
// that pins nothing as killed. The runner takes a smaller floor only from
// MUTATION_HANG_FLOOR_MS, which exists for the runner's own tests (a fixture gate's
// baseline is milliseconds) and which runtime/gates/integrity.mjs refuses on a
// command line, for exactly the reason above.

export const HANG_FACTOR = 20;
export const HANG_FLOOR_MS = 5_000;

/**
 * The floor the runner applies: HANG_FLOOR_MS, unless MUTATION_HANG_FLOOR_MS is a
 * positive integer (the runner's own tests only). Anything else falls back rather than
 * reading as 0, an immediate kill, or NaN, no bound at all.
 * @param {NodeJS.ProcessEnv} env
 * @returns {number}
 */
export function hangFloor(env) {
  const raw = env.MUTATION_HANG_FLOOR_MS;
  return /^[1-9]\d*$/.test(raw ?? '') ? Number(raw) : HANG_FLOOR_MS;
}

/** True when the entry records a timeout as (one of) its reasons. */
export function acceptsTimeout(m) {
  const alts = typeof m.expect_detail === 'string' ? [m.expect_detail] : m.expect_detail;
  return alts.some((s) => s.includes('timed out'));
}

/**
 * The bound for one entry's mutant run.
 * @param {object} m          the manifest entry
 * @param {number|undefined} baseMs  its gate's green baseline (run phase only), if known
 * @param {{defaultMs: number, floorMs?: number}} opts
 * @returns {number} milliseconds, always a positive integer
 */
export function entryTimeoutMs(m, baseMs, { defaultMs, floorMs = HANG_FLOOR_MS }) {
  // Only a positive integer is a bound: the gate timer (setTimeout) reads 0, a negative
  // value or NaN as "fire at once", and a fractional one is a typo.
  if (m && typeof m.timeout_ms === 'number' && Number.isInteger(m.timeout_ms) && m.timeout_ms > 0) {
    if (baseMs === undefined || !acceptsTimeout(m)) return m.timeout_ms;
    return Math.min(m.timeout_ms, Math.max(floorMs, Math.ceil(HANG_FACTOR * baseMs)));
  }
  return defaultMs;
}
