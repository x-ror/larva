// Shared fixture for the mutation gate's own tests (run-mutations*.test.mjs).
//
// Each case drives the real runner as a subprocess against a THROWAWAY git tree
// (`--root=` / `--manifest=`), never the repo. Split out of run-mutations.test.mjs
// so the slow cases — the ones that must wait out a real timeout — can live in
// their own file: every manifest entry gated on run-mutations.test.mjs runs that
// whole file once (plus once for its baseline), so every second in it is paid per
// entry. See run-mutations.hang.test.mjs for what the split measured.

import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

export const RUNNER = join(dirname(fileURLToPath(import.meta.url)), '..', 'run-mutations.mjs');

// The fixture source. `VALUE` is what the gate asserts on; a mutation that changes
// it makes the gate red, and one that only touches the comment leaves it green.
export const SOURCE = `// fixture module — MARKER
export const VALUE = 'expected';
export const OTHER = 'untouched';
`;

// The fixture gate. Distinct assertion messages so expect_detail can tell the two
// failure modes apart, which is the whole point of the field.
export const GATE = `import test from 'node:test';
import assert from 'node:assert/strict';
import { VALUE, OTHER } from './src.mjs';
test('value is expected', () => {
  assert.equal(VALUE, 'expected', 'THE-RECORDED-REASON');
});
test('other is untouched', () => {
  assert.equal(OTHER, 'untouched', 'AN-UNRELATED-REASON');
});
`;

export function makeTree(mutations, { source = SOURCE, gate = GATE } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'lava-mut-'));
  mkdirSync(join(dir, 'fx'), { recursive: true });
  writeFileSync(join(dir, 'fx', 'src.mjs'), source);
  writeFileSync(join(dir, 'fx', 'gate.test.mjs'), gate);
  writeFileSync(join(dir, 'manifest.json'), JSON.stringify({ mutations }, null, 2));
  // A real git repo: the runner refuses to touch sources it cannot restore, and
  // that refusal is itself one of the behaviours under test.
  const git = (...a) => execFileSync('git', a, { cwd: dir, stdio: 'pipe' });
  git('init', '-q');
  git('config', 'user.email', 't@t');
  git('config', 'user.name', 't');
  git('add', '-A');
  git('commit', '-qm', 'fixture');
  return dir;
}

// Asynchronous, so the cases of one file can run at once (each test file runs them
// under describe({ concurrency })): the runner is a subprocess that waits on further
// subprocesses, so a case is almost all waiting. Resolves with the exit status and
// stdout then stderr, as spawnSync gave them.
function spawnRunner(dir, extra, env) {
  return new Promise((resolve, reject) => {
    const child = spawn(
      process.execPath,
      [RUNNER, `--root=${dir}`, `--manifest=${join(dir, 'manifest.json')}`, ...extra],
      { cwd: dir, env, stdio: ['ignore', 'pipe', 'pipe'] },
    );
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => (stdout += d));
    child.stderr.on('data', (d) => (stderr += d));
    child.on('error', reject);
    child.on('close', (status) => resolve({ status, out: stdout + stderr }));
  });
}

export function run(dir, extra = [], env = {}) {
  return spawnRunner(dir, extra, { ...process.env, ...env });
}

export const entry = (over = {}) => ({
  name: 'fixture dies when VALUE is broken',
  why: 'the gate must observe VALUE',
  source: 'fx/src.mjs',
  find: "export const VALUE = 'expected';",
  replace: "export const VALUE = 'BROKEN';",
  gate: 'node-test:fx/gate.test.mjs',
  expect_detail: 'THE-RECORDED-REASON',
  class: 'gate',
  ...over,
});

export const sourceOf = (dir) => readFileSync(join(dir, 'fx', 'src.mjs'), 'utf8');

export async function withTree(mutations, opts, fn) {
  const dir = makeTree(mutations, opts);
  try {
    return await fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

// A stand-in for the `odin` compiler, so `odin:` gates can be driven without the
// toolchain (the runner honours ODIN=). gateOdin calls it as
// `build <pkg> -build-mode:test -collection:lava=<root> … -out:<exe>`; the stub
// writes `green` or `mutant` as the shell body of <exe>, chosen by whether the
// fixture source carries the mutation, after sleeping `buildDelay` seconds. A body
// of `null` writes nothing and still exits 0 — a build that "succeeds" with no
// executable. Returns the stub's absolute path, for ODIN=.
export const ODIN_PASS = 'echo "All tests were successful."';
export function odinStub(dir, { green = ODIN_PASS, mutant, buildDelay = 0 }) {
  const body = (exe) =>
    exe === null ? 'exit 0' : `printf '%s\\n' '#!/bin/sh' ${shq(exe)} > "$out" && chmod +x "$out"`;
  const path = join(dir, 'odin-stub.sh');
  writeFileSync(
    path,
    '#!/bin/sh\n' +
      'for a in "$@"; do case "$a" in\n' +
      '  -out:*) out="${a#-out:}" ;;\n' +
      '  -collection:lava=*) root="${a#-collection:lava=}" ;;\n' +
      'esac; done\n' +
      `sleep ${buildDelay}\n` +
      'mkdir -p "$(dirname "$out")"\n' +
      `if grep -q BROKEN "$root/fx/src.mjs"; then ${body(mutant)}; else ${body(green)}; fi\n`,
  );
  chmodSync(path, 0o755);
  return path;
}
const shq = (s) => `'${s.replace(/'/g, `'\\''`)}'`;

// MUTATION_BASE, MUTATION_OPT, MUTATION_HANG_FLOOR_MS and MUTATION_MEMORY_MAX are set
// explicitly per case and stripped otherwise, so a value in the developer's shell cannot
// decide a verdict here. The memory cap is off unless a case sets it: a scope per gate
// costs ~5 ms, 0.25 s of this file's cases (node --test, 4 cores, 3 runs each way), and
// what the cap changes is pinned where it is set, in run-mutations.cap.test.mjs and the
// signal cases (which start the runner with its default, the cap on where available).
export function runClean(dir, extra = [], env = {}) {
  const base = { ...process.env };
  delete base.MUTATION_BASE;
  delete base.MUTATION_OPT;
  delete base.LAVA_OPT;
  delete base.MUTATION_HANG_FLOOR_MS;
  delete base.MUTATION_MEMORY_MAX;
  return spawnRunner(dir, extra, { ...base, MUTATION_MEMORY_MAX: 'off', ...env });
}

// A stand-in for systemd's user manager: `systemd-run` and `systemctl` on PATH, so the
// memory cap's paths run on every machine without a real cgroup OOM kill (each real one
// is a kernel OOM event the desktop reports; the real-kernel cases are opt-in, see
// run-mutations.cap.test.mjs). It feeds the runner the two channels a real scope does:
//   * `systemd-run … --unit=<u> … -- <cmd>` execs <cmd> in place, as the real one does,
//     with FAKE_UNIT=<u> in its environment; `fail: true` refuses as a machine without a
//     user manager does ("Failed to connect to bus"), exit 1.
//   * `systemctl --user show -p ActiveState -p Result <u>.scope` answers failed/oom-kill
//     once <dir>/<u>.oom exists — what a gate standing in for a kernel kill writes before
//     it SIGKILLs itself (OOM_KILL below) — and inactive/success otherwise;
//     `reset-failed <u>.scope` removes it. Every call is logged to <dir>/systemctl.log,
//     every systemd-run argv to <dir>/systemd-run.log.
// Returns { env, dir }: env carries PATH and FAKE_SYSTEMD for runClean.
export function fakeSystemd(root, { fail = false } = {}) {
  const dir = join(root, 'fakesd');
  mkdirSync(dir, { recursive: true });
  // Strict on purpose: it takes only the argv the runner needs and refuses anything else,
  // so a runner that drops --scope, misspells a property or names the unit without
  // .scope fails here as it would fail on real systemd. Where real systemd is lenient
  // (systemd 259, run against `true`: an unknown `-p` property is left out of
  // `show`'s answer, a unit name without a suffix is read as <name>.service, which is
  // not loaded and answers inactive/success), the fake answers the same.
  writeFileSync(
    join(dir, 'systemd-run'),
    '#!/bin/sh\n' +
      'echo "$*" >> "$FAKE_SYSTEMD/systemd-run.log"\n' +
      (fail ? 'echo "Failed to connect to bus: No medium found" >&2\nexit 1\n' : '') +
      'case "$1 $2 $3 $5 $7 $8 $9" in\n' +
      '  "--user --scope -q -p -p MemorySwapMax=0 --") ;;\n' +
      '  *) echo "fake systemd-run: unexpected argv: $*" >&2; exit 1 ;;\n' +
      'esac\n' +
      'case "$4" in --unit=?*) ;; *) echo "fake systemd-run: no --unit: $*" >&2; exit 1 ;; esac\n' +
      'case "$6" in MemoryMax=?*) ;; *) echo "fake systemd-run: no MemoryMax: $*" >&2; exit 1 ;; esac\n' +
      'unit="${4#--unit=}"\nshift 9\n' +
      'FAKE_UNIT="$unit" exec "$@"\n',
  );
  writeFileSync(
    join(dir, 'systemctl'),
    '#!/bin/sh\n' +
      'echo "$*" >> "$FAKE_SYSTEMD/systemctl.log"\n' +
      'bad() { echo "fake systemctl: unexpected argv: $*" >&2; exit 1; }\n' +
      '[ "$1" = --user ] || bad "$@"\n' +
      'for a; do last="$a"; done\n' +
      'case "$last" in *.scope) u="${last%.scope}" ;; *) u= ;; esac\n' +
      'case "$2" in\n' +
      '  show)\n' +
      '    if [ -n "$u" ] && [ -f "$FAKE_SYSTEMD/$u.oom" ]; then st=failed; res=oom-kill; else st=inactive; res=success; fi\n' +
      '    shift 2\n' +
      '    while [ "$#" -gt 1 ]; do\n' +
      '      [ "$1" = -p ] || bad show "$@"\n' +
      '      case "$2" in ActiveState) echo "ActiveState=$st" ;; Result) echo "Result=$res" ;; esac\n' +
      '      shift 2\n' +
      '    done ;;\n' +
      '  reset-failed) [ "$#" -eq 3 ] && [ -n "$u" ] || bad "$@"; rm -f "$FAKE_SYSTEMD/$u.oom" ;;\n' +
      '  kill) [ "$#" -eq 5 ] && [ "$3 $4" = "-s SIGKILL" ] && [ -n "$u" ] || bad "$@" ;;\n' +
      '  *) bad "$@" ;;\n' +
      'esac\n',
  );
  chmodSync(join(dir, 'systemd-run'), 0o755);
  chmodSync(join(dir, 'systemctl'), 0o755);
  return { dir, env: { PATH: `${dir}:${process.env.PATH}`, FAKE_SYSTEMD: dir } };
}

// The built test of a gate the cap kills, under fakeSystemd: it marks its scope
// oom-killed and SIGKILLs itself, as the kernel's OOM killer would.
export const OOM_KILL = 'touch "$FAKE_SYSTEMD/$FAKE_UNIT.oom"; kill -KILL $$';
