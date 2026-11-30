#!/usr/bin/env node
// Mutation gate: prove each recorded test actually dies when the code it claims to
// pin is broken.
//
// CLAUDE.md section 6 already required this by hand ("A test is not done until a
// mutation has failed it"). Doing it by hand depends on remembering to, and three
// tests in #321 got past exactly that: an oracle case that threw inside its own
// setup and so printed identical output on both runtimes, a property suite that
// compared zero inputs after a NaN run count, and an event-loop test whose timer
// handed platform_poll a positive timeout — which counts as progress by itself, so
// the no-progress tick under test never happened. All three passed. All three
// passed just as well with the code they pinned deleted.
//
// The runner is only worth as much as its own honesty, so it refuses to report on
// anything it cannot establish:
//   * the sources it patches must be clean, or it cannot restore them (a git status
//     that FAILS is not clean either — see gitClean)
//   * `source` must stay inside the repo root
//   * `find` must appear exactly once; missing or ambiguous is a FAILURE, not a skip
//   * the gate must be GREEN before mutating, or "it went red" proves nothing
//   * red must be red for the RECORDED reason (expect_detail), or the mutation is
//     not pinning what it names
//   * sources are restored on every way out: the `exit` listener for a normal, thrown
//     or process.exit() end, and a SIGINT/SIGTERM/SIGHUP handler that first kills the
//     gate's process group (Node emits no `exit` on death by signal). bin/lava is
//     rebuilt in `finally` when a mutation dirtied the binary. SIGKILL runs nothing; a
//     journal in the git dir lets the NEXT run name the file it left mutated
// A runner that skipped the green baseline would report success for a gate that was
// already broken, which is the same class of defect it exists to catch. That is not
// hypothetical for this file: every rule above replaced a version that looked right
// and did nothing, and run-mutations.test.mjs pins each one.
//
// GATE KINDS
//   web:<case>                     ONE tests/web case through scripts/run-web-oracle.mjs
//                                  against a mutant bin/lava — the same build and the
//                                  same runner as `make test-web`, narrowed to the case.
//                                  RED = non-zero exit; GREEN also needs the summary to
//                                  count the case, so a run of nothing is not a pass.
//   dom:<case>                     the same for one tests/dom case (both its views)
//                                  through scripts/run-dom-oracle.mjs.
//   odin:<package>:<test.name>     one Odin test, single runner thread; a package in
//                                  scripts/leak-checked.mk is built with
//                                  ODIN_TEST_FAIL_ON_BAD_MEMORY, as its make target is.
//   node-test:<path>               a node:test file.
//   make:<target>                  any Makefile target — for a gate that needs a
//                                  real socket (the *-smoke targets) or a
//                                  multi-step harness. RED = non-zero exit.
//
// `expect_detail` (REQUIRED): a substring the RED output must contain, OR an
// array of alternatives (any one match counts). Going red is not enough — a
// mutation can break something unrelated and look like it worked. That happened
// while seeding this manifest: a mis-escaped `\\d` in a replacement produced the
// regex /^\\d+$/, which matches a literal backslash, so EVERY request 400'd and
// the parity phase failed. The gate reported "killed" and the smuggling phase it
// was supposed to pin never ran.
//
// Hang pins may fail as a timeout OR as a RangeError from runaway string growth
// under a forged exec, depending on the runner — both prove the reintroduced
// global replace is wrong; the array form records that.
//
// Usage:
//   node scripts/run-mutations.mjs                 # all
//   node scripts/run-mutations.mjs --filter=clone  # substring match on `name`
//   node scripts/run-mutations.mjs --list
//   node scripts/run-mutations.mjs --changed       # only entries the diff can affect
//   node scripts/run-mutations.mjs --shard=2/3     # the 2nd of 3 disjoint slices (CI fan-out)
//   (CI: CHANGED on pull requests, three shards on master; both report and do not block
//   until #191 closes — .github/workflows/ci.yml; the two #191 entries are quarantined)
//   node scripts/run-mutations.mjs --report=x.tsv  # also write one TSV row per entry
//   MUTATION_OPT=none|minimal|speed                # opt level of mutant builds (default none)
//   MUTATION_ROOT=<dir>, --root=<dir>              # the tree to mutate (default: this repo)
//   MUTATION_MANIFEST=<f>, --manifest=<f>          # the manifest (default tests/mutation-manifest.json)
//   MUTATION_BASE=<rev>                            # --changed's base (default merge-base with
//                                                  # origin/master); for the runner's fixture trees
//   NODE_BIN=<path>                                # node for node-test:/web:/dom: gates (default this one)
//   ODIN=<path>                                    # the Odin compiler for odin: gates (default odin)
//   MUTATION_TIMEOUT_MS=N                          # default per-gate bound (default 120000)
//   manifest timeout_ms                            # per-entry override (hang pins use 30000;
//                                                  # cut at a baseline-scaled bound, lib/hang-bound.mjs);
//                                                  # on a web:/dom: entry, the oracle runner's per-case
//                                                  # bound (CASE_TIMEOUT_SEC) instead
//   manifest quarantine                            # "#N — reason": a miss is printed, not a failure
//                                                  # (lib/mutation-quarantine.mjs)
//   MUTATION_HANG_FLOOR_MS=N                       # the runner's own tests only (lib/hang-bound.mjs)
//   MUTATION_MEMORY_MAX=8G|<n>[KMGT]|off           # cgroup memory cap per gate (default 8G), through
//                                                  # systemd-run --user --scope; uncapped, with one
//                                                  # line saying so, where that does not work. A gate
//                                                  # the cap kills reports "killed by the memory cap",
//                                                  # which only an expect_detail naming "memory cap"
//                                                  # accepts (lib/mutation-cap.mjs)

import {
  appendFileSync,
  readFileSync,
  writeFileSync,
  realpathSync,
  rmSync,
  existsSync,
} from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { constants as osConstants } from 'node:os';
import { join, dirname, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { VIEWS as DOM_VIEWS } from './lib/dom-oracle.mjs';
import { entryTimeoutMs as hangBound, hangFloor } from './lib/hang-bound.mjs';
import { LEAK_DEFINE, leakCheckedPackages } from './lib/leak-checked.mjs';
import { quarantineError, quarantineIssue } from './lib/mutation-quarantine.mjs';
import { selectChanged } from './lib/mutation-select.mjs';
import {
  CAP_KILLED,
  capKillRecorded,
  memoryMax,
  probeScope,
  scopeArgs,
  settleScope,
  stopScope,
} from './lib/mutation-cap.mjs';

const args = process.argv.slice(2);
const argOf = (name) => {
  const hit = args.find((a) => a.startsWith(`--${name}=`));
  return hit === undefined ? undefined : hit.slice(name.length + 3);
};

// ROOT and MANIFEST are overridable so this runner can be driven against a
// throwaway fixture tree. They were hardcoded, which meant the only way to test
// the gate was to write the real manifest — i.e. the gate that exists to catch
// untested assertions could not itself be tested. See run-mutations.test.mjs.
//
// realpath once up front so containment checks and missing-source fallbacks
// compare against the same canonical root (a lexical ROOT + realpath'd source
// can disagree when the repo itself is reached through a symlink).
const ROOT_LEXICAL = resolve(
  process.env.MUTATION_ROOT ?? argOf('root') ?? join(dirname(fileURLToPath(import.meta.url)), '..'),
);
let ROOT;
try {
  ROOT = realpathSync(ROOT_LEXICAL);
} catch {
  ROOT = ROOT_LEXICAL;
}
const MANIFEST = resolve(
  process.env.MUTATION_MANIFEST ??
    argOf('manifest') ??
    join(ROOT, 'tests', 'mutation-manifest.json'),
);
const NODE_BIN = process.env.NODE_BIN ?? process.execPath;
const ODIN = process.env.ODIN ?? 'odin';

const filter = argOf('filter') ?? '';
const listOnly = args.includes('--list');
const changedOnly = args.includes('--changed');
const reportPath = argOf('report');
if (reportPath === '') die('--report wants a path');

// Optimization level for every build made while mutating (the baseline build, each
// mutant, and what a `make:` gate builds through its own prerequisite). The gates
// compare OBSERVABLE output — a Chrome recording vs lava, a test's assertion — and none
// of that depends on how hard LLVM worked, while every web:/dom:/make: entry rebuilds
// bin/lava and used to pay `-o:speed` each time. The baseline is built at the same
// level, so "green before, red after" still compares like with like.
//
// The restore build at the end does NOT use this: it runs with the caller's own
// environment, so bin/lava is left at the level `make build` would have produced.
const MUTATION_OPT = process.env.MUTATION_OPT || 'none';
// LAVA_JS_OVERRIDE=1 makes scripts/build.sh link the dev-only binary that loads
// pkg/runtime/js from disk, and then skip the relink when a mutation touched only
// embedded JS (loader.odin, js_override_dir). Most web:/dom: entries mutate JS, so
// they stop paying a link each. The restore build does not set it, so the bin/lava
// left behind is a normal one that embeds its JS.
const mutantEnv = () => ({ ...process.env, LAVA_OPT: MUTATION_OPT, LAVA_JS_OVERRIDE: '1' });

function die(msg) {
  console.error(`mutation gate: ${msg}`);
  process.exit(1);
}

// --- manifest ---------------------------------------------------------------

let manifest;
try {
  manifest = JSON.parse(readFileSync(MANIFEST, 'utf8'));
} catch (err) {
  die(`${MANIFEST} is not valid JSON: ${err.message}`);
}
if (!Array.isArray(manifest.mutations) || manifest.mutations.length === 0) {
  die(`${MANIFEST} has no mutations — an empty manifest must not read as a pass`);
}

// expect_detail is REQUIRED, not optional. It was optional, which meant an entry
// added without it silently reverted to "any red counts" — the exact behaviour
// 82d8a0e exists to remove. An entry that genuinely cannot name its failure text
// should say so with an explicit empty-string opt-out, so the choice is visible in
// the manifest rather than inferred from an absent key. A non-empty string[] is
// also allowed: any alternative may match (hang pins that sometimes timeout and
// sometimes throw RangeError under forged exec).
const REQUIRED = ['name', 'why', 'source', 'find', 'replace', 'gate', 'expect_detail'];
function isValidExpectDetail(v) {
  if (typeof v === 'string') return true;
  if (!Array.isArray(v) || v.length === 0) return false;
  return v.every((s) => typeof s === 'string' && s !== '');
}
function expectDetailMatches(expect, detail) {
  if (expect === '') return true;
  if (typeof expect === 'string') return detail.includes(expect);
  return expect.some((s) => detail.includes(s));
}
function formatExpectDetail(expect) {
  if (typeof expect === 'string') return expect;
  return expect.join(' | ');
}
// What the mutated code protects, so the manifest can be read (and cut) by it:
//   security   a hostile page, a poisoned prototype, a forged input or request
//   isolation  one page, VM or connection seeing another's state
//   lifetime   allocation, protect/unprotect, teardown, kills and limits
//   parity     the Chrome-observable surface (an oracle case, a recorded wire format)
//   gate       a gate's, oracle runner's or tool's own honesty
// Required, and from this list: a missing or misspelt class must not read as a keep.
const CLASSES = ['security', 'isolation', 'lifetime', 'parity', 'gate'];

// The names a failing gate prints for its test: `test` for a node-test: entry, the odin
// test name with and without its package for an odin: one, and for a web:/dom: case its
// name and the `FAIL` line its runner prints for any failure (per view for dom:).
function testNames(m) {
  if (m.test) return [m.test];
  const odin = /^odin:[^:]*:(.+)$/.exec(m.gate);
  if (odin) return [odin[1], odin[1].slice(odin[1].indexOf('.') + 1)];
  const oracle = /^(web|dom):(.+)$/.exec(m.gate);
  if (!oracle) return [];
  const units =
    oracle[1] === 'dom' ? [oracle[2], ...DOM_VIEWS.map((v) => `${oracle[2]}.${v}`)] : [oracle[2]];
  return units.flatMap((u) => [u, `FAIL ${u}`]);
}

for (const [i, m] of manifest.mutations.entries()) {
  for (const field of REQUIRED) {
    // Two fields may legitimately be empty. `expect_detail: ''` is a deliberate,
    // visible opt-out. `replace: ''` is a DELETION — the canonical mutation for a
    // guard clause, and the shape the two format-guard entries need; rejecting it
    // forced a fake non-empty replacement that no longer described the break.
    if (field === 'expect_detail') {
      if (!isValidExpectDetail(m.expect_detail)) {
        die(`mutation #${i} is missing "expect_detail"`);
      }
      continue;
    }
    const mayBeEmpty = field === 'replace';
    if (typeof m[field] !== 'string' || (m[field] === '' && !mayBeEmpty)) {
      die(`mutation #${i} is missing "${field}"`);
    }
  }
  if (m.find === m.replace) die(`mutation "${m.name}" does not change anything`);
  if (m.class === undefined) die(`mutation "${m.name}" has no "class"`);
  if (!CLASSES.includes(m.class)) {
    die(`mutation "${m.name}" has class "${m.class}" — one of ${CLASSES.join(', ')}`);
  }
  // A test's own name matches its ✖ line (node:test) or its [ERROR] line (odin) whenever
  // that test goes red, for any reason: such an entry records which test, never why.
  const names = testNames(m);
  const alts = typeof m.expect_detail === 'string' ? [m.expect_detail] : m.expect_detail;
  if (alts.some((s) => names.includes(s))) {
    die(
      `mutation "${m.name}": expect_detail is only its test's name — record the assertion message`,
    );
  }
  // Optional `test`: the ONE test in a `node-test:` file this mutation must kill.
  // Without it the gate runs the whole file per entry, and a file that many entries
  // share is paid for once per entry — measured, the runner's own 21 entries were
  // 307 s of a 648 s full run (150 entries, 4 cores, Larva environment).
  // Narrowing is also stricter, not looser: a mutation that breaks some OTHER test
  // in the file no longer counts.
  if (m.test !== undefined) {
    if (typeof m.test !== 'string' || m.test === '') {
      die(`mutation "${m.name}" has an empty "test"`);
    }
    if (!m.gate.startsWith('node-test:')) {
      die(`mutation "${m.name}" names a "test" but its gate is not node-test:`);
    }
  }
  // Optional `quarantine`: "<issue ref> — <reason>" (scripts/lib/mutation-quarantine.mjs).
  if (m.quarantine !== undefined) {
    const why = quarantineError(m.quarantine);
    if (why) die(`mutation "${m.name}": ${why}`);
  }
  // Both oracle runners read an empty argv as "every case", so a web:/dom: gate with
  // no case would silently widen back to the whole suite it exists to narrow.
  if (/^(?:web|dom):$/.test(m.gate)) {
    die(`mutation "${m.name}" names no case in its gate "${m.gate}"`);
  }
}

// One baseline per (gate, test) pair: a narrowed run and a whole-file run of the
// same file are different measurements and different green/red questions.
const gateKey = (m) => (m.test ? `${m.gate}#${m.test}` : m.gate);

let selected = filter
  ? manifest.mutations.filter((m) => m.name.includes(filter))
  : manifest.mutations;
if (selected.length === 0) die(`no mutation matches --filter=${filter}`);

// --- --changed ----------------------------------------------------------------
//
// The full gate is minutes because it rebuilds per entry; while iterating on one
// file almost none of those entries can change their answer. `--changed` keeps an
// entry only when the diff against the merge-base with the default branch touches
// something that entry reads, and keeps EVERYTHING when the machinery changed. What
// an entry reads, per gate kind, and the machinery are one table and one rule in
// scripts/lib/mutation-select.mjs, tested there as a table of paths.
//
// The Makefile used to be machinery too, which made every Makefile edit a full run
// (2427 s for 539 entries: one local run on 16 cores, PR #176's gate). Only a
// `make:` gate reads a recipe: `odin:` calls the compiler directly, `node-test:`
// calls node, and `web:`/`dom:` reach the Makefile only through `make build`, a
// one-line call into scripts/build.sh, which stays machinery.
//
// What it cannot see: a shared helper a gate imports that the table does not name,
// or a non-test source of a package another entry's test calls into. So this is the
// iteration and review form, not a replacement — the full `make test-mutation` is
// still what proves the whole manifest.
//
// The base is not a parameter. `--changed=HEAD` would select nothing and exit 0,
// which is a bypass with a flag's name. MUTATION_BASE, like MUTATION_ROOT and
// MUTATION_MANIFEST, exists for the fixture trees in run-mutations.test.mjs; nothing
// stops a caller from setting them, so a run that does is not the gate CI runs (the
// Makefile target and ci.yml set none of them).
function git(argv, { tolerate = false } = {}) {
  const env = { ...process.env };
  delete env.NODE_TEST_CONTEXT;
  const r = spawnSync('git', argv, { cwd: ROOT, encoding: 'utf8', env, maxBuffer: 64 << 20 });
  if (r.status !== 0) {
    if (tolerate) return null;
    die(`--changed: git ${argv.join(' ')} failed (exit ${r.status}): ${(r.stderr ?? '').trim()}`);
  }
  return r.stdout;
}

function changedBase() {
  if (process.env.MUTATION_BASE) {
    return git(['rev-parse', '--verify', `${process.env.MUTATION_BASE}^{commit}`]).trim();
  }
  for (const ref of ['origin/master', 'origin/main']) {
    const out = git(['merge-base', 'HEAD', ref], { tolerate: true });
    if (out && out.trim()) return out.trim();
  }
  // Not a pass: with no base there is no diff, and "nothing changed" would be a guess.
  die(
    '--changed: no merge-base with origin/master or origin/main — run `git fetch origin master` ' +
      '(a fresh single-branch clone does not have it), or run the full gate',
  );
}

function changedEntries(entries) {
  const base = changedBase();
  const lines = (out) => out.split('\n').filter((l) => l !== '');
  // Base vs the WORKING TREE (committed, staged and unstaged), plus untracked files:
  // a gate file that exists only on disk is still a gate file that changed.
  // --no-renames: porcelain diff detects renames by default and then lists only the
  // NEW path, so an entry still naming the old source or gate file was never
  // selected and --changed exited 0 on an entry the full gate fails. Without rename
  // detection a rename is a delete plus an add, and both paths are listed.
  const changed = new Set([
    ...lines(git(['diff', '--name-only', '--no-renames', base])),
    ...lines(git(['ls-files', '--others', '--exclude-standard'])),
  ]);
  const short = base.slice(0, 7);

  // Entries as they stood at the base, to spot a new or edited one. A manifest
  // that did not exist there (or does not parse) makes every entry new.
  const manifestRel = MANIFEST.startsWith(ROOT + sep)
    ? MANIFEST.slice(ROOT.length + 1)
        .split(sep)
        .join('/')
    : null;
  let before = new Set();
  const old = manifestRel ? git(['show', `${base}:${manifestRel}`], { tolerate: true }) : null;
  if (old) {
    try {
      before = new Set((JSON.parse(old).mutations ?? []).map((m) => JSON.stringify(m)));
    } catch {
      before = new Set();
    }
  }

  const { machinery, kept } = selectChanged(entries, { changed, before });
  if (machinery.length > 0) {
    console.log(
      `mutation gate: --changed vs ${short}: ${machinery.join(', ')} changed — running all ${entries.length}`,
    );
    return kept;
  }
  console.log(
    `mutation gate: --changed vs ${short}: ${changed.size} changed path(s), ` +
      `${kept.length} of ${entries.length} mutation(s) affected`,
  );
  return kept;
}

if (changedOnly) {
  selected = changedEntries(selected);
  if (selected.length === 0) {
    // Exit 0, and say exactly what that 0 means. It is not "the manifest passed".
    console.log(
      'mutation gate: nothing to run — no recorded mutation reads a path this diff touches.\n' +
        'This is NOT a full pass; `make test-mutation` without CHANGED runs every entry.',
    );
    process.exit(0);
  }
}

// --shard=i/n splits the selection into n disjoint slices for parallel CI jobs. It
// shards by GATE, not by entry: the baseline is paid once per gate, so a gate split
// across two jobs would pay it twice. Gates go, heaviest first, to the least-loaded
// slice; ties break by key, so every job computes the same partition. The weight is
// the mean seconds per entry of each gate kind, x10 and rounded — only the ratio
// matters. Measured: one full local run of 551 entries (16 cores, under a concurrent
// load) after web:/dom: narrowing — odin 305.8 s/221 = 1.4, make 85.5 s/75 = 1.1,
// web 64.2 s/94 = 0.7, dom 14.7 s/33 = 0.45, node-test 53.9 s/128 = 0.4. Not a CI
// number; the earlier weights came from x-ror/lava CI run 43643808196, before there
// were web:/dom: gates.
const shardArg = argOf('shard');
if (shardArg !== undefined) {
  const sm = /^([1-9][0-9]*)\/([1-9][0-9]*)$/.exec(shardArg);
  if (!sm || Number(sm[1]) > Number(sm[2]))
    die(`--shard must be i/n with 1 <= i <= n, got ${shardArg}`);
  const [index, count] = [Number(sm[1]) - 1, Number(sm[2])];
  const groups = new Map();
  for (const m of selected) {
    const k = gateKey(m);
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(m);
  }
  const KIND_WEIGHT = { __proto__: null, odin: 14, make: 11, web: 7, dom: 5, 'node-test': 4 };
  const weight = (k) => (KIND_WEIGHT[k.slice(0, k.indexOf(':'))] ?? 11) * groups.get(k).length;
  const order = [...groups.keys()].sort(
    (a, b) => weight(b) - weight(a) || (a < b ? -1 : a > b ? 1 : 0),
  );
  const load = new Array(count).fill(0);
  const mine = new Set();
  for (const k of order) {
    let best = 0;
    for (let i = 1; i < count; i++) if (load[i] < load[best]) best = i;
    load[best] += weight(k);
    if (best === index) mine.add(k);
  }
  selected = selected.filter((m) => mine.has(gateKey(m)));
  if (selected.length === 0) {
    console.log(`mutation gate: shard ${shardArg} has no entries (fewer gates than shards).`);
    process.exit(0);
  }
}

// " [quarantined #N]" after a quarantined entry's verdict, "" otherwise.
const qTag = (m) => (m.quarantine ? ` [quarantined ${quarantineIssue(m.quarantine)}]` : '');

if (listOnly) {
  for (const m of selected) console.log(`${m.gate}${qTag(m)}\n  ${m.name}\n  ${m.why}\n`);
  process.exit(0);
}

// --- gates ------------------------------------------------------------------

// Every gate returns {ok, detail}. `ok: false` is RED, which under mutation is
// what we want and on the baseline is a hard stop.
// `timeout` bounds the gate's RUN; an odin: gate's compile keeps the default bound.
// `caseMs`: a web:/dom: entry's timeout_ms, the oracle runner's own per-case bound.
function runGate(gate, test, timeout = GATE_TIMEOUT_MS, caseMs = undefined) {
  const [kind, ...rest] = gate.split(':');
  if (kind === 'web' || kind === 'dom') return gateOracle(kind, rest.join(':'), timeout, caseMs);
  if (kind === 'odin') return gateOdin(rest[0], rest[1], timeout);
  if (kind === 'node-test') return gateNodeTest(rest.join(':'), test, timeout);
  if (kind === 'make') return gateMake(rest.join(':'), timeout);
  die(`unknown gate kind "${kind}" in "${gate}"`);
}

// NODE_TEST_CONTEXT is stripped from every child. When node's own test runner
// spawns something, it sets this so a NESTED `node --test` reports up to the parent
// instead of standing alone — and a nested run with a FAILING test then exits 0.
// Measured: `node --test <failing>` exits 1, and `NODE_TEST_CONTEXT=child-v8 node
// --test <failing>` exits 0. Inherited, that makes every `node-test:` gate report
// green no matter what, so the baseline passes and every mutation reads SURVIVED.
// This runner is spawned from a node:test file by its own tests, and `make
// test-mutation` can be invoked from any harness that sets it, so the fix belongs
// here rather than in the caller.
// A mutation may reintroduce a spin — several in this manifest deliberately do,
// since the bug class they pin is "a global regex replace never terminates". Odin's
// test runner has no default per-test timeout and no test here calls
// set_fail_timeout, so without a bound at THIS level a spinning gate runs until the
// allocator gives up: measured at 6.2 GB RSS and still climbing after 39 s locally,
// 3m16s on a CI runner, and SIGKILL at 17 s under a 4 GB cap — where the kill
// leaves no [ERROR] line, so the verdict degraded to WRONG REASON naming nothing
// about memory. `set_fail_timeout` is NOT the fix: Odin implements terminate as
// pthread_cancel, which in deferred mode never fires inside a JIT allocation loop,
// and would unwind a thread holding JSC and malloc locks if it did.
//
// Default 120s so make:test-http-smoke (~40s both backends) still baselines green.
// Hang pins set `timeout_ms: 30000` in the manifest — the spin is immediate under
// forged exec, and three 120s hangs were burning CI budget and killing the job
// mid-suite — and are cut sooner still, at a bound scaled from their gate's green
// baseline (scripts/lib/hang-bound.mjs). MUTATION_TIMEOUT_MS overrides the default
// only (not per-entry).
// Empty / non-numeric / non-positive env values fall back rather than producing
// NaN or 0, which Node treats as "no timeout" / immediate kill respectively.
function positiveIntMs(raw, fallback) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const n = Number(raw);
  if (!Number.isFinite(n) || !Number.isInteger(n) || n <= 0) return fallback;
  return n;
}
const GATE_TIMEOUT_MS = positiveIntMs(process.env.MUTATION_TIMEOUT_MS, 120_000);

// Hang pins are cut at a bound scaled from their gate's green baseline; the rule,
// its constants and why a real run must not change them live in
// scripts/lib/hang-bound.mjs.
// MUTATION_HANG_FLOOR_MS lowers the floor for the runner's own tests only, whose
// fixture gates baseline in milliseconds. ONE object feeds both the bound and the
// header line, so the floor the header states is the floor applied: with a separate
// constant for the header, a floor changed at the bound's call site went unseen.
const HANG_BOUNDS = { defaultMs: GATE_TIMEOUT_MS, floorMs: hangFloor(process.env) };
const baselineMs = new Map(); // gate -> ms its green baseline took (run phase only)

// A web:/dom: entry's timeout_ms bounds each lava run of its case (gateOracle), so the
// gate itself keeps the default bound.
function caseBoundMs(m) {
  const oracle = /^(?:web|dom):/.test(m.gate);
  return oracle && Number.isInteger(m.timeout_ms) && m.timeout_ms > 0 ? m.timeout_ms : undefined;
}

function entryTimeoutMs(m) {
  return hangBound(m, baselineMs.get(gateKey(m)), HANG_BOUNDS);
}

// The child in flight, if any. Its pid leads its own process group, which is what the
// signal handler kills; `runningUnit` names its memory-cap scope, when it has one.
let running = null;
let runningUnit = null;

// The memory cap every gate runs under (scripts/lib/mutation-cap.mjs): the MemoryMax=
// value, or null when MUTATION_MEMORY_MAX=off or this machine cannot make a capped
// scope. Decided once, after selection, by the probe at the start of the run.
let CAP = null;
let scopeSeq = 0;

function killGroup(pid) {
  if (!pid || process.platform === 'win32') return;
  try {
    process.kill(-pid, 'SIGKILL');
  } catch {
    // group already gone
  }
}

const MAX_OUTPUT = 64 * 1024 * 1024;

// Asynchronous, and that is what makes the runner interruptible: while a gate runs,
// the event loop is free, so a SIGINT/SIGTERM/SIGHUP listener gets its turn. With
// spawnSync it never did, and a registered listener only swallowed the signal (see the
// handler below). Resolves with {status, stdout, stderr[, timedOut | capKilled]} as
// spawnSync gave them; it never rejects.
//
// detached: on POSIX the child is a new process-group leader, so a timeout kills the
// whole group — node --test workers (isolation=process) stay in the group and would
// otherwise orphan a for(;;){} spin.
//
// Under CAP the command runs in its own capped scope (`cap: false` opts out: git). The
// scope does not change the group: systemd-run execs the command in place.
function capture(bin, argv, opts = {}) {
  const env = { ...(opts.env ?? process.env) };
  delete env.NODE_TEST_CONTEXT;
  const timeout = opts.timeout ?? GATE_TIMEOUT_MS;
  const unit =
    CAP !== null && opts.cap !== false ? `lava-mutation-${process.pid}-${++scopeSeq}` : null;
  return new Promise((resolve) => {
    let child;
    try {
      const [file, args] = unit
        ? ['systemd-run', [...scopeArgs(unit, CAP), bin, ...argv]]
        : [bin, argv];
      child = spawn(file, args, {
        cwd: opts.cwd,
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
        detached: process.platform !== 'win32',
      });
    } catch (err) {
      resolve({ status: -1, stdout: '', stderr: String(err.message) });
      return;
    }
    running = child;
    runningUnit = unit;
    const out = { stdout: [], stderr: [] };
    let size = 0;
    let timedOut = false;
    let overflow = false;
    let settled = false;
    const finish = (r) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (running === child) {
        running = null;
        runningUnit = null;
      }
      resolve(r);
    };
    const timer = setTimeout(() => {
      timedOut = true;
      killGroup(child.pid);
      if (unit) stopScope(unit);
    }, timeout);
    for (const fd of ['stdout', 'stderr']) {
      child[fd].on('data', (d) => {
        size += d.length;
        if (size > MAX_OUTPUT) {
          if (!overflow) killGroup(child.pid);
          overflow = true;
          return;
        }
        out[fd].push(d);
      });
    }
    child.on('error', (err) => finish({ status: -1, stdout: '', stderr: String(err.message) }));
    child.on('close', (code, signal) => {
      const stdout = Buffer.concat(out.stdout).toString('utf8');
      const stderr = Buffer.concat(out.stderr).toString('utf8');
      // The cap first: its kill is a SIGKILL from outside like any other, and read as one
      // below it scored as the timeout every hang pin records.
      const result = unit && (code !== 0 || signal) ? settleScope(unit) : '';
      if (result === 'oom-kill' && !timedOut && !overflow) {
        killGroup(child.pid);
        finish({
          status: -1,
          stdout,
          stderr: `gate ${CAP_KILLED} (MemoryMax=${CAP})`,
          capKilled: true,
        });
        return;
      }
      // Any other SIGKILL from outside (the system OOM killer, an uncapped run) reads as
      // a timeout, as it did under spawnSync: the hang pins record that text.
      if (timedOut || signal === 'SIGKILL') {
        killGroup(child.pid);
        finish({ status: -1, stdout, stderr: `gate timed out after ${timeout}ms`, timedOut: true });
      } else if (overflow) {
        finish({ status: -1, stdout, stderr: `gate output exceeded ${MAX_OUTPUT} bytes` });
      } else {
        finish({ status: code ?? -1, stdout, stderr });
      }
    });
  });
}

// A timed-out or cap-killed gate is RED with a detail that says so, never a silent hang
// and never a verdict about something else.
function timedOut(r) {
  if (r.capKilled) return { ok: false, detail: r.stderr, capKilled: true };
  return r.timedOut ? { ok: false, detail: r.stderr } : null;
}

// Build and run are separate steps so the entry's timeout bounds only the RUN.
// `odin test` did both under one clock, so the compile sat inside every hang pin's
// budget and dominated its baseline: 0.89–0.98 s to build cmd/lava with exactly the
// flags below against 0.07 s to run the resulting regexp_pollution_immunity binary
// (3 builds and 1 run, wall clock, 4 cores). A baseline that is >90% compiler says
// nothing about how long a healthy RUN takes, which is all the hang bound should
// scale with. `odin build -build-mode:test` produces the same test executable
// without running it. The build keeps the default bound: a mutant can make the
// compiler slow, but it cannot make it spin.
//
// Native archives first. pkg/html's tests link the C shim's archive, which
// scripts/build-native-deps.sh rebuilds when the .c is newer than it; `odin build`
// never does. Without this step a mutated shim was judged against the clean archive,
// and once a web:/dom: entry's build had rebuilt it from a mutant, every later odin:
// entry linked that mutant's (restoring the .c does not rebuild anything). Up to date,
// the script is a stat and exits: 0.03 s, one run, 16 cores.
const NATIVE_DEPS = join(ROOT, 'scripts', 'build-native-deps.sh');

// A package the Makefile leak-checks is leak-checked here too (scripts/lib/leak-checked.mjs):
// a test that leaks fails with core/testing's "Memory failure in `<pkg>.<test>` …"
// [ERROR] line, which is what an entry pinning a leak records.
let LEAK_CHECKED;
try {
  LEAK_CHECKED = new Set(leakCheckedPackages(ROOT));
} catch (err) {
  die(err.message);
}

const ODIN_TRACKER_LINE = /\[ERROR\] --- \[[^\]]*\] <\s*[\d.]+\w*\s*\/\s*[\d.]+\w*> </;

async function gateOdin(pkg, testName, timeout) {
  if (existsSync(NATIVE_DEPS)) {
    const n = await capture(NATIVE_DEPS, [], { cwd: ROOT, timeout: GATE_TIMEOUT_MS });
    const nTo = timedOut(n);
    if (nTo) return nTo;
    if (n.status !== 0) {
      return { ok: false, detail: failDetail(n, `build-native-deps.sh exited ${n.status}`) };
    }
  }
  const out = join(ROOT, 'bin', '.mutation-odin.bin');
  // Remove the previous entry's executable first. If a build ever fails without a
  // non-zero status, the old binary must not be there to run and answer for it.
  rmSync(out, { force: true });
  const b = await capture(
    ODIN,
    [
      'build',
      join(ROOT, pkg),
      '-build-mode:test',
      `-collection:lava=${ROOT}`,
      '-define:ODIN_TEST_THREADS=1',
      `-define:ODIN_TEST_NAMES=${testName}`,
      ...(LEAK_CHECKED.has(pkg.replace(/\/+$/, '')) ? [LEAK_DEFINE] : []),
      `-out:${out}`,
    ],
    { timeout: GATE_TIMEOUT_MS },
  );
  const bTo = timedOut(b);
  if (bTo) return bTo;
  if (b.status !== 0 || !existsSync(out)) {
    // A mutant that does not compile is RED, with the compiler's own line.
    const err = (b.stdout + b.stderr).split('\n').find((l) => l.includes('Error:'));
    return { ok: false, detail: err ? err.trim() : `odin build exited ${b.status}` };
  }
  const t0 = Date.now();
  const r = await capture(out, [], { timeout });
  const runMs = Date.now() - t0;
  const to = timedOut(r);
  if (to) return to;
  const text = r.stdout + r.stderr;
  // Read the summary line rather than trusting the status alone.
  if (/\bAll tests were successful\.|The test was successful\./.test(text)) {
    return { ok: true, detail: 'odin test passed', runMs };
  }
  // A crash has no [ERROR] line. When the Odin runner catches the signal it
  // exits 1 and names it in its summary ("Signal caught: Segmentation_Fault");
  // surface that, or a crash records as the same "exited 1" as any other red. An
  // assert that fires has none of those lines, only "[FATAL] … runtime assertion:",
  // so [FATAL] is the fallback: first, it would shadow the signal summary, which a
  // caught signal also prints a [FATAL] line ahead of.
  //
  // core/testing's memory tracker lists every allocation still live when a test ends as
  // an [ERROR] line, `<  cur/ peak> <total> (n/m) :: pkg.test`. Under the leak define (a
  // leak-checked package) a test that panics or crashes leaves some, printed after the
  // [FATAL] line that says why and ahead of the "Signal caught:" summary: read as the
  // first [ERROR] they turned a panic or a segfault into an allocation size. They are
  // never why; "Memory failure in `…`", the leak verdict, is a separate line.
  const lines = text.split('\n').filter((l) => !ODIN_TRACKER_LINE.test(l));
  const err =
    lines.find(
      (l) => l.includes('[ERROR]') || l.includes('Error:') || l.includes('Signal caught:'),
    ) ?? lines.find((l) => l.includes('[FATAL]'));
  // "odin test exited N" is the text manifest entries record for a signal-killed
  // or runner-caught crash, so it stays worded as it was when `odin test` ran both.
  return { ok: false, detail: err ? err.trim() : `odin test exited ${r.status}` };
}

// `make` gates own their own build, so the runner must not also rebuild for them —
// `rebuild: false` is correct even for an embedded-JS mutation here, because the
// target's own `build` prerequisite picks the patched source up.
async function gateMake(target, timeout) {
  // mutantEnv: the target's own `build` prerequisite is a mutant build too.
  const r = await capture('make', [target], { cwd: ROOT, env: mutantEnv(), timeout });
  const to = timedOut(r);
  if (to) return to;
  if (r.status === 0) return { ok: true, detail: `make ${target} passed` };
  return { ok: false, detail: failDetail(r, `make ${target} exited ${r.status}`) };
}

// What a red `make:` or oracle gate reports. Keep the phase label AND the tail of
// the target's own output. Preferring the labelled line alone was tuned to
// run-http-smoke.sh's "FAILED: <phase> checks failed" shape, and every other target
// fell through to make's generic `*** [Makefile:N: target] Error 1` — which names
// the target but never the reason, so `expect_detail` on such an entry could assert
// nothing better than "make failed", which RED already means. The oracle gates take
// the same reading so a converted `make:test-web` entry is judged on the same text.
function failDetail(r, fallback) {
  const lines = (r.stdout + r.stderr).split('\n');
  const labelled = lines.filter((l) => /FAILED: .* checks failed/.test(l));
  const generic = lines.filter((l) => /^FAIL |FAILED|Error \d/.test(l));
  // The last few non-empty, non-make-noise lines are where a target that prints its
  // own diagnosis puts it.
  const tail = lines.filter((l) => l.trim() !== '' && !/^make(\[\d+\])?:/.test(l)).slice(-4);
  const parts = [...new Set([...labelled, ...generic, ...tail])].map((l) => l.trim());
  return parts.length ? parts.join(' | ') : fallback;
}

// A red oracle case adds what its runner printed about the mismatch: the exit-code line,
// the first differing line (`got:`) and the first line of the mutant's stderr. Read as
// failDetail alone it kept `FAIL <case>` and the summary table's tail, so an entry could
// record no more than WHICH case went red, and a mutant that crashed the case read the
// same as one that changed a line of its output.
function oracleDetail(r, fallback) {
  const lines = (r.stdout + r.stderr).split('\n');
  const said = [];
  for (let i = 0; i < lines.length; i++) {
    if (/^\s+(?:got: |exit code -?\d)/.test(lines[i])) said.push(lines[i].trim());
    else if (/^\s+stderr:$/.test(lines[i]) && lines[i + 1]) said.push(lines[i + 1].trim());
  }
  return [failDetail(r, fallback), ...new Set(said)].join(' | ');
}

// One oracle case, through the suite's own runner — the command `make test-web` /
// `make test-dom` runs, with the case on argv. LAVA_BIN is set to the tree's
// bin/lava, as those recipes set it: that is the path build() writes, so an
// inherited LAVA_BIN would have the oracle judge a binary no mutant was built into. The mutant bin/lava is built by the
// loop before the gate (buildsBinary), as `make test-web`'s `build` prerequisite
// did. The case-count floor still applies: the runners check it against the whole
// cases directory before looking at argv, and a case that does not exist exits 2.
//
// Exit 0 is not enough for GREEN. The runners print
// `<suite> oracle: P pass, K known, F fail`; a run whose P + K is 0 judged nothing,
// and a green baseline on it would make every mutation SURVIVED for a case nobody
// ran — the same hole gateNodeTest closes for a test name that matches nothing.
//
// A web:/dom: entry's `timeout_ms` is handed to the oracle runner as its per-case bound
// (CASE_TIMEOUT_SEC, default 30 s), not used as the gate's: a mutant case that prints
// its verdict and then never ends was killed by the runner at 30 s, and the runner's
// report — the `got:` line the entry records — is only there if the runner does the
// killing. As the gate's bound it would cut the runner off first and leave "gate timed
// out" instead (timers-delay-coercion's throwing-conversion entry: 30.5 s of a 760 s
// full run, base 4b4b0f63, 16 cores).
async function gateOracle(suite, name, timeout, caseMs) {
  const r = await capture(NODE_BIN, [join(ROOT, 'scripts', `run-${suite}-oracle.mjs`), name], {
    cwd: ROOT,
    env: {
      ...mutantEnv(),
      LAVA_BIN: join(ROOT, 'bin', 'lava'),
      ...(caseMs === undefined ? {} : { CASE_TIMEOUT_SEC: String(caseMs / 1000) }),
    },
    timeout,
  });
  const to = timedOut(r);
  if (to) return to;
  if (r.status !== 0) {
    return { ok: false, detail: oracleDetail(r, `${suite} oracle exited ${r.status}`) };
  }
  const sm = new RegExp(`^${suite} oracle: (\\d+) pass, (\\d+) known, \\d+ fail$`, 'm').exec(
    r.stdout,
  );
  if (!sm || Number(sm[1]) + Number(sm[2]) === 0) {
    return { ok: false, detail: `${suite}:${name} ran no case — no summary counted it` };
  }
  return { ok: true, detail: `${suite} oracle passed ${name}` };
}

const escapeRe = (str) => str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

async function gateNodeTest(relPath, test, timeout) {
  const argv = ['--test'];
  // Anchored and escaped: the name is a literal, not a pattern an entry can widen.
  if (test) argv.push(`--test-name-pattern=^${escapeRe(test)}$`);
  argv.push(join(ROOT, relPath));
  const r = await capture(NODE_BIN, argv, { timeout });
  const to = timedOut(r);
  if (to) return to;
  const text = r.stdout + r.stderr;
  if (r.status === 0) {
    // A name that matches NOTHING still exits 0: node reports the file itself as
    // one passing test (verified on node 26.13.0: `ℹ tests 1`, `ℹ pass 1`). So status
    // and counts cannot tell "the named test passed" from "no such test" — only
    // the named test's own pass line can. Without this check a typo in `test`, or
    // a renamed test, gives a green baseline and then SURVIVED for a mutation that
    // was never observed by anything.
    if (test && !new RegExp(`^\\s*(?:✔|ok \\d+ -) ${escapeRe(test)}(?: \\(|$)`, 'm').test(text)) {
      return {
        ok: false,
        detail: `test "${test}" did not run in ${relPath} — no test has exactly that name`,
      };
    }
    return { ok: true, detail: 'node:test passed' };
  }
  // BOTH the failing test name and the assertion message. Returning only the `✖`
  // line gave the test's NAME and threw the reason away, so `expect_detail` could
  // never name why a gate went red — only which test did. An assertion message is
  // the one string an author controls and the natural thing to record.
  const lines = text.split('\n');
  const names = lines.filter((l) => /^\s*✖ /.test(l) && !/failing tests:/.test(l));
  const reasons = lines.filter((l) => /Error(\s\[[A-Z_]+\])?:/.test(l));
  const detail = [...new Set([...names, ...reasons])].map((l) => l.trim()).join(' | ');
  return { ok: false, detail: detail || `node --test exited ${r.status}` };
}

// --- patching ---------------------------------------------------------------

// A non-zero git status is NOT "clean". It returned only stdout, and
// `git status --porcelain -- ../outside` exits 128 with EMPTY stdout — so a path
// that escaped the repo read as clean and the runner then rewrote a file outside
// it. Paired with the containment check in applyMutation.
async function gitClean(relPaths) {
  const r = await capture('git', ['status', '--porcelain', '--', ...relPaths], {
    cwd: ROOT,
    cap: false,
  });
  if (r.status !== 0) {
    die(`git status failed for [${relPaths.join(', ')}] (exit ${r.status}): ${r.stderr.trim()}`);
  }
  return r.stdout.trim();
}

const originals = new Map(); // absolute path -> original text

// A C/C++ source: a mutation of one can leave a native archive built from the mutant.
const NATIVE_SOURCE = /\.(?:c|h|cc|cpp)$/;
let mutatedNative = false; // a native source was patched during this run
let mutantBinary = false; // a mutant bin/lava may have been built during this run

// --- the journal: what a SIGKILLed run left behind ----------------------------
//
// Nothing runs on SIGKILL, so the mutant stays in the tree. The next run used to see it
// as an ordinary uncommitted edit and print "commit or stash them first" — advice that
// commits the mutant. The journal, written before a source is patched and removed once
// it is restored, lets that run say which file and which entry instead. It lives in the
// git dir, so it is never a working-tree change and never shows in `git status`.
function journalPath() {
  const out = git(['rev-parse', '--git-path', 'lava-mutation-journal.json'], { tolerate: true });
  return out ? resolve(ROOT, out.trim()) : null;
}
let JOURNAL;

// Only the run that wrote the journal removes it: a run that dies on finding someone
// else's leftover must leave the journal for the next one.
let journalOwned = false;

function writeJournal(m) {
  if (!JOURNAL) return;
  journalOwned = true;
  const sources = [
    ...new Set([...originals.keys()].map((f) => relative(ROOT, f)).concat(m.source)),
  ];
  // A write that fails is the tree's fault, not the entry's: thrown, it read as STALE.
  try {
    writeFileSync(JOURNAL, JSON.stringify({ pid: process.pid, entry: m.name, sources }) + '\n');
  } catch (err) {
    die(
      `cannot write the mutation journal ${JOURNAL}: ${err.message} — without it a killed run cannot be recovered`,
    );
  }
}

function clearJournal() {
  if (JOURNAL) rmSync(JOURNAL, { force: true });
}

// Is `pid` another mutation run that is still alive? On Linux the command line says; a
// pid that exists but runs something else is a recycled one.
function runnerAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0 || pid === process.pid) return false;
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  try {
    return readFileSync(`/proc/${pid}/cmdline`, 'utf8').includes('run-mutations');
  } catch {
    return true;
  }
}

async function checkLeftover() {
  JOURNAL = journalPath();
  if (!JOURNAL || !existsSync(JOURNAL)) return;
  let j = null;
  try {
    j = JSON.parse(readFileSync(JOURNAL, 'utf8'));
  } catch {
    j = null;
  }
  if (j && runnerAlive(j.pid)) {
    die(`another mutation run (pid ${j.pid}) is mutating this tree — wait for it or stop it`);
  }
  const sources = Array.isArray(j?.sources) ? j.sources.filter((s) => typeof s === 'string') : [];
  // Restored since (by hand, or by a checkout): the journal is all that is left.
  if (sources.length === 0 || (await gitClean(sources)) === '') {
    clearJournal();
    return;
  }
  const list = sources.join(' ');
  die(
    `a previous mutation run (pid ${j.pid}) was killed while ${list} carried the mutation ` +
      `"${j.entry}" (journal: ${JOURNAL}).\n` +
      `if ${list} still holds that mutant, restore it:  git checkout -- ${list}\n` +
      `if ${list} now holds your own edit, keep it and delete ${JOURNAL}\n` +
      `then run again.`,
  );
}

// Restore each file independently. A single writeFileSync throw used to abort the
// loop, leave the remaining entries mutated on disk, and surface as an uncaught
// exception instead of a list of unrestored paths.
function restoreAll() {
  const failed = [];
  for (const [file, text] of [...originals]) {
    try {
      writeFileSync(file, text);
      originals.delete(file);
    } catch (err) {
      failed.push(`${file}: ${err.message}`);
    }
  }
  if (originals.size === 0 && journalOwned) {
    clearJournal();
    journalOwned = false;
  }
  return failed;
}

function reportUnrestored(failed) {
  if (failed.length === 0) return;
  console.error(
    `mutation gate: failed to restore ${failed.length} source(s):\n  ${failed.join('\n  ')}`,
  );
  if (process.exitCode === 0 || process.exitCode === undefined) process.exitCode = 1;
}

// An 'exit' listener is synchronous and runs on every normal, thrown and
// process.exit() path, which is what restoring files needs. It does NOT run on death
// by signal: the handler below covers SIGINT/SIGTERM/SIGHUP, and the journal covers
// SIGKILL.
process.on('exit', () => reportUnrestored(restoreAll()));

// SIGINT/SIGTERM/SIGHUP: kill the gate's process group, restore, rebuild the native
// archives if a C source was patched (as the normal path does), then re-raise so the
// parent sees death by that signal.
//
// This only works because capture() is asynchronous. The runner used to be synchronous
// throughout (spawnSync), and a listener registered then never got a turn while its
// presence removed Node's default disposition: measured, Ctrl-C and `kill -TERM` were
// both swallowed and the run went on to exit 0 with "mutation gate ok". So it had no
// listener, and a signal killed the runner while the detached gate — its own process
// group, which a terminal's SIGINT does not reach — kept running against the mutant,
// and the mutant stayed on disk. Everything here is synchronous on purpose: nothing
// after it may run.
const SIGNALS = ['SIGINT', 'SIGTERM', 'SIGHUP'];
function onSignal(sig) {
  for (const s of SIGNALS) process.removeAllListeners(s);
  console.error(`\nmutation gate: interrupted by ${sig} — stopping the gate, restoring sources`);
  if (running) killGroup(running.pid);
  if (runningUnit) stopScope(runningUnit);
  reportUnrestored(restoreAll());
  if (mutatedNative && existsSync(NATIVE_DEPS)) {
    const n = spawnSync(NATIVE_DEPS, [], { cwd: ROOT, stdio: 'ignore', timeout: GATE_TIMEOUT_MS });
    if (n.status !== 0) {
      console.error(
        'mutation gate: a native archive may be built from mutated source — run make native-deps',
      );
    }
  }
  if (mutantBinary) {
    console.error('mutation gate: bin/lava may be built from mutated source — run make build');
  }
  process.kill(process.pid, sig);
  // Not reached when the re-raise kills us; the conventional status if it did not.
  process.exit(128 + (osConstants.signals[sig] ?? 1));
}

function applyMutation(m) {
  // Containment is enforced up front for every selected source; see the pre-flight
  // loop. Doing it here as well was unreachable — gitClean rejects an escaping path
  // first — which is why the check moved rather than being duplicated.
  const file = resolve(ROOT, m.source);
  const text = readFileSync(file, 'utf8');
  const hits = text.split(m.find).length - 1;
  if (hits === 0) {
    throw new Error(
      `"find" does not appear in ${m.source} — the code moved, so this mutation no longer describes it`,
    );
  }
  if (hits > 1) {
    throw new Error(`"find" appears ${hits}x in ${m.source} — ambiguous, make it unique`);
  }
  if (!originals.has(file)) originals.set(file, text);
  // Journal first: a SIGKILL between the two writes leaves a journal naming a clean
  // file, which the next run reads as restored.
  writeJournal(m);
  if (NATIVE_SOURCE.test(m.source)) mutatedNative = true;
  // A literal splice, NOT String.replace: with a string pattern, `$&`, `$\``,
  // `$'` and `$n` in the REPLACEMENT are substitution patterns, so a replacement
  // containing them would silently write text the manifest does not record —
  // and "it went red" would then be reported about a patch nobody wrote.
  const at = text.indexOf(m.find);
  writeFileSync(file, text.slice(0, at) + m.replace + text.slice(at + m.find.length));
}

// `restore: true` is the one build that must NOT take MUTATION_OPT — it is what is
// left on disk as bin/lava when the run ends.
async function build({ restore = false } = {}) {
  const r = await capture('make', ['build'], {
    cwd: ROOT,
    env: restore ? process.env : mutantEnv(),
  });
  if (r.status !== 0) throw new Error(`make build failed:\n${(r.stdout + r.stderr).slice(-2000)}`);
}

// A mutant build that fails is that ENTRY's red, not the run's: thrown, it ended the
// run with no verdict and every later entry unrun. The verdict is the one its
// make:test-web form got from the red `make` — red, with the build's own diagnosis
// read as gateMake reads it — so the recorded reason still decides KILLED or WRONG
// REASON. Returns null when the build succeeded.
async function buildMutant() {
  const r = await capture('make', ['build'], { cwd: ROOT, env: mutantEnv() });
  if (r.status === 0) return null;
  // A build the memory cap killed is scored as a gate's cap kill (capKillRecorded), never
  // as an ordinary red that an empty or loose expect_detail would accept.
  if (r.capKilled) return { ok: false, detail: r.stderr, capKilled: true };
  return { ok: false, detail: failDetail(r, `make build exited ${r.status}`) };
}

// --- run --------------------------------------------------------------------

const touched = [...new Set(selected.map((m) => m.source))];

// Containment is checked HERE, before git is asked anything. It used to live inside
// applyMutation, where it was unreachable: gitClean runs first over the same paths
// and `git status -- ../outside` already exits 128, so the containment branch could
// never fire and its test could only pass by matching git's message instead. A
// security check that another check always shadows is not a check.
//
// realpathSync, not just resolve: resolve is lexical and does not follow symlinks,
// while readFileSync and writeFileSync do — so a committed in-repo symlink pointing
// outside passed the prefix test, and the runner then rewrote the target.
for (const rel of touched) {
  const lexical = resolve(ROOT, rel);
  let real;
  try {
    real = realpathSync(lexical);
  } catch {
    // A source that does not exist yet is caught later, by applyMutation's read,
    // with a message about the file rather than about paths.
    real = lexical;
  }
  if (real !== ROOT && !real.startsWith(ROOT + sep)) {
    die(`"source" escapes the repo root: ${rel} -> ${real}`);
  }
}

await checkLeftover();
const dirty = await gitClean(touched);
if (dirty) {
  die(
    `these sources have uncommitted changes, so they cannot be safely restored:\n${dirty}\n` +
      `commit or stash them first`,
  );
}

// The cap is decided here, once: after --list and --changed have exited, so neither
// pays the probe, and before the first gate. ONE line when it cannot apply.
let capWanted;
try {
  capWanted = memoryMax(process.env);
} catch (err) {
  die(err.message);
}
if (capWanted !== null) {
  const probe = probeScope();
  if (probe.ok) {
    CAP = capWanted;
  } else {
    console.log(
      `mutation gate: no memory cap — \`systemd-run --user --scope\` does not work here (${probe.why}); gates run uncapped`,
    );
  }
}
const capLine = CAP ? `memory cap ${CAP} per gate` : 'no memory cap';
console.log(
  `mutation gate: ${selected.length} mutation(s), mutant builds at -o:${MUTATION_OPT}, hang floor ${HANG_BOUNDS.floorMs}ms, ${capLine}\n`,
);

// Where the minutes go, by gate kind — printed at the end. A run that got slow
// should say which kind did it without anyone bisecting the manifest by hand.
const startedAt = Date.now();
const spent = new Map(); // gate kind -> { n, ms }
const slowest = []; // { name, ms }
const secs = (ms) => `${(ms / 1000).toFixed(1)}s`;
// --report=<path>: one TSV row per entry (index, name, gate, verdict, seconds,
// detail), so a baseline or a before/after comparison is a join on `name` rather
// than a parse of the `[i/N]` lines. Appended as each entry finishes, so a run cut
// short still leaves the rows it reached. Tabs and newlines in a field become spaces.
const tsvField = (s) => String(s).replace(/[\t\r\n]+/g, ' ');
function reportRow(m, verdict, ms, detail) {
  if (reportPath === undefined) return;
  const row = [checked, m.name, m.gate, verdict, (ms / 1000).toFixed(1), detail.split('\n')[0]];
  appendFileSync(reportPath, row.map(tsvField).join('\t') + '\n');
}
if (reportPath !== undefined) {
  writeFileSync(reportPath, 'index\tname\tgate\tverdict\tseconds\tdetail\n');
}

function charge(m, ms) {
  const kind = m.gate.split(':')[0];
  const e = spent.get(kind) ?? { n: 0, ms: 0 };
  e.n++;
  e.ms += ms;
  spent.set(kind, e);
  slowest.push({ name: m.name, ms });
}

let failures = 0;
let checked = 0;
// Quarantined entries that were not killed: printed and counted, never failures.
const quarantinedMisses = [];
// A non-kill: a failure of the run, or a quarantined entry's miss.
function missed(m) {
  if (m.quarantine) quarantinedMisses.push(m);
  else failures++;
}
// Two different questions, previously conflated into one flag:
//   needsBuild    — must bin/lava be built BEFORE the gate runs? `web:`/`dom:`
//                   need that (the oracle runner only runs the binary), and so does
//                   an entry marked `rebuild` (a node-test: gate that spawns
//                   bin/lava, such as tests/stdio); `odin:` compiles its own
//                   package, other `node-test:` gates never touch the binary, and a
//                   `make:` target carries its own `build` prerequisite.
//   dirtiesBinary — did anything we ran leave bin/lava built from patched source?
//                   A `make:` gate DOES, precisely because of that prerequisite —
//                   so `--filter` over only `make:` entries used to finish with a
//                   clean git tree, a success message, and a bin/lava on disk that
//                   validated Content-Length with the reverted, poisonable check.
const buildsBinary = (m) => m.rebuild === true || /^(?:web|dom):/.test(m.gate);
const needsBuild = selected.some(buildsBinary);
const dirtiesBinary = selected.some((m) => buildsBinary(m) || m.gate.startsWith('make:'));

for (const s of SIGNALS) process.on(s, onSignal);

try {
  if (needsBuild) {
    process.stdout.write('  baseline build ... ');
    await build();
    console.log('ok');
  }

  // Baseline: every gate must be GREEN before anything is mutated. A gate that is
  // already red would "go red" under mutation for free.
  const gates = new Map(selected.map((m) => [gateKey(m), m]));
  for (const [gate, m] of gates) {
    process.stdout.write(`  baseline ${gate} ... `);
    const b0 = Date.now();
    const r = await runGate(m.gate, m.test);
    // What a healthy run of this gate costs — the yardstick for its hang pins.
    baselineMs.set(gate, r.runMs ?? Date.now() - b0);
    if (!r.ok) {
      console.log('RED');
      die(`gate "${gate}" is already failing before any mutation:\n    ${r.detail}`);
    }
    console.log('green');
  }
  console.log('');

  for (const m of selected) {
    checked++;
    process.stdout.write(`  [${checked}/${selected.length}] ${m.name}\n           ... `);
    try {
      applyMutation(m);
      if (buildsBinary(m) || m.gate.startsWith('make:')) mutantBinary = true;
    } catch (err) {
      // A manifest entry that no longer describes the code is a FAILURE, not a
      // skip: silently passing over it would quietly drop the coverage this gate
      // exists to guarantee, which is the same shape as the defects it catches.
      failures++;
      console.log(`STALE${qTag(m)}`);
      console.log(`           ${err.message}`);
      reportRow(m, 'STALE', 0, err.message);
      continue;
    }
    const t0 = Date.now();
    try {
      const built = buildsBinary(m) ? await buildMutant() : null;
      const caseMs = caseBoundMs(m);
      const r =
        built ??
        (await runGate(m.gate, m.test, caseMs ? GATE_TIMEOUT_MS : entryTimeoutMs(m), caseMs));
      const ms = Date.now() - t0;
      process.stdout.write(`${secs(ms)} `);
      if (r.ok) {
        missed(m);
        console.log(`SURVIVED${qTag(m)}`);
        reportRow(m, `SURVIVED${qTag(m)}`, ms, r.detail);
        console.log(`           the gate still passes with this code broken.`);
        console.log(`           expected to catch: ${m.why}`);
        console.log(`           gate: ${m.gate}`);
      } else if (
        r.capKilled
          ? !capKillRecorded(m.expect_detail, r.detail)
          : m.expect_detail && !expectDetailMatches(m.expect_detail, r.detail)
      ) {
        // Red, but not for the recorded reason — so this mutation is not pinning
        // what it claims to. Treated as a failure, because a mutation that breaks
        // something unrelated proves nothing about the test it names. A cap kill
        // counts only for an entry that records the cap (capKillRecorded): it says
        // the mutant grew, not which assertion caught it.
        missed(m);
        console.log(`WRONG REASON${qTag(m)}`);
        reportRow(m, `WRONG REASON${qTag(m)}`, ms, r.detail);
        console.log(
          `           expected the failure to mention: ${formatExpectDetail(m.expect_detail)}`,
        );
        console.log(`           got: ${r.detail.split('\n')[0]}`);
      } else {
        reportRow(m, `killed${qTag(m)}`, ms, r.detail);
        console.log(`killed${qTag(m)} (${r.detail.split('\n')[0]})`);
      }
    } finally {
      charge(m, Date.now() - t0);
      restoreAll();
    }
  }
} finally {
  restoreAll();
  // A mutated C/C++ source can leave a native archive built from the mutant: gateOdin
  // rebuilds the archives before each build, but nothing does after the last one, and an
  // odin:-only run never reaches the restore build below. A bare `odin test pkg/html`
  // afterwards would link the mutant's shim. Rebuilt here from the restored source, on
  // the failure path too.
  if (selected.some((m) => NATIVE_SOURCE.test(m.source)) && existsSync(NATIVE_DEPS)) {
    process.stdout.write('\n  restore native archives ... ');
    const n = await capture(NATIVE_DEPS, [], { cwd: ROOT, timeout: GATE_TIMEOUT_MS });
    if (n.status === 0) {
      console.log('ok');
    } else {
      console.error(
        `FAILED — a native archive may be built from mutated source (exit ${n.status})`,
      );
      if (process.exitCode === 0 || process.exitCode === undefined) process.exitCode = 1;
    }
  }
  // In the FINALLY, not as the last statement of the try. It was the latter, so any
  // throw out of the loop — a `replace` that does not compile, a transient build
  // failure — skipped it while `restoreAll` still tidied the sources, leaving a
  // clean git tree and a bin/lava built from the mutated source with nothing on
  // screen. That is the exact state the needsBuild/dirtiesBinary split exists to
  // prevent, re-entered through the exception path.
  if (dirtiesBinary) {
    process.stdout.write('\n  restore build ... ');
    try {
      await build({ restore: true });
      console.log('ok');
    } catch (err) {
      // Report rather than mask whatever is already propagating. A successful
      // mutation loop with a failed rebuild would otherwise exit 0 while bin/lava
      // still carries mutated source — CI treats that as a pass.
      console.error(`FAILED — bin/lava may be built from mutated source: ${err.message}`);
      if (process.exitCode === 0 || process.exitCode === undefined) process.exitCode = 1;
    }
  }
}

console.log('');
if (checked > 0) {
  const kinds = [...spent].sort((a, b) => b[1].ms - a[1].ms);
  console.log(
    `time: ${secs(Date.now() - startedAt)} total — ` +
      kinds.map(([k, e]) => `${k} ${secs(e.ms)}/${e.n}`).join(', '),
  );
  const top = slowest.sort((a, b) => b.ms - a.ms).slice(0, 3);
  for (const s of top) console.log(`  slowest: ${secs(s.ms)}  ${s.name}`);
  console.log('');
}
// Quarantined misses are named and counted on their own line, before the verdict, so
// neither form of the verdict line can hide them.
const qCount = quarantinedMisses.length;
if (qCount > 0) {
  const issues = [...new Set(quarantinedMisses.map((m) => quarantineIssue(m.quarantine)))];
  console.log(
    `mutation gate: ${qCount} quarantined mutation(s) not killed, not counted as failures (${issues.join(', ')}):\n` +
      quarantinedMisses.map((m) => `  ${m.name}\n`).join(''),
  );
}
if (failures > 0) {
  console.error(
    `mutation gate FAILED: ${failures}/${checked - qCount} mutation(s) did not do their job —\n` +
      `either the test survived the break (it is asserting something else), or the\n` +
      `manifest entry no longer matches the code it describes.`,
  );
  process.exit(1);
}
console.log(
  `mutation gate ok: ${checked - qCount}/${checked - qCount} test(s) died as recorded` +
    (qCount > 0 ? `; ${qCount} quarantined not killed.` : '.'),
);
