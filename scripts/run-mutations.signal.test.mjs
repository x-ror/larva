// The mutation gate under a signal: what a Ctrl-C, a `kill`, or a CI cancellation
// leaves behind.
//
// Every manifest replacement is, by construction, the pre-fix code — often the
// vulnerable one — so a run stopped mid-entry must not leave it in the tree, and the
// gate it was running (its own process group, so a timeout can kill node --test's
// workers) must not keep running against it. Both happened: the runner restored only
// from process.on('exit'), which Node does not emit on death by signal, so SIGTERM
// left the mutant on disk and the detached gate running as an orphan.
//
// SIGKILL cannot be handled at all; what the runner can do is notice the leftover on
// its next run and say which file to restore, rather than the generic "uncommitted
// changes … commit or stash them" — committing it would commit the mutant.
//
// Apart from run-mutations.test.mjs for the reason the hang tests are: these wait for a
// gate to start, and every entry gated on that file runs it whole.

import test, { describe } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { RUNNER, SOURCE, entry, sourceOf, withTree } from './lib/run-mutations-fixture.mjs';
import { probeScope } from './lib/mutation-cap.mjs';

// Where a capped scope can be made, the runner puts every gate in one by default
// (scripts/lib/mutation-cap.mjs), so the cases below run with the wrapper active and the
// signal path must reach a gate inside it; each SIGTERM/SIGINT case checks the gate
// really ran in a scope. The uncapped variant keeps the path a machine without a user
// systemd takes.
const CAPPED = process.platform === 'linux' && probeScope().ok;
// In a scope of THAT runner's (lava-mutation-<runner pid>-<n>): these tests may run inside
// a gate of an outer mutation run, whose own scope every process here is in.
const inCapScope = (pid, runner) =>
  readFileSync(`/proc/${pid}/cgroup`, 'utf8').includes(`lava-mutation-${runner}-`);

// A gate that is green on the clean source and, on the mutant, writes its pid to $MARK
// and then waits far longer than any test: the runner is signalled while it waits.
const SLOW_GATE =
  "import { writeFileSync } from 'node:fs';\n" +
  "import { VALUE } from './src.mjs';\n" +
  "if (VALUE !== 'expected') {\n" +
  '  writeFileSync(process.env.MARK, String(process.pid));\n' +
  '  setTimeout(() => {}, 600_000);\n' +
  '}\n';

// The runner as a child whose exit SIGNAL is visible (the fixture's run() keeps only the
// status), with a cleaned environment as runClean() builds it.
function start(dir, env) {
  const base = { ...process.env };
  delete base.MUTATION_BASE;
  delete base.MUTATION_OPT;
  delete base.LAVA_OPT;
  delete base.MUTATION_HANG_FLOOR_MS;
  delete base.MUTATION_MEMORY_MAX;
  delete base.NODE_TEST_CONTEXT;
  const child = spawn(
    process.execPath,
    [RUNNER, `--root=${dir}`, `--manifest=${join(dir, 'manifest.json')}`],
    { cwd: dir, env: { ...base, ...env }, stdio: ['ignore', 'pipe', 'pipe'] },
  );
  let out = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', (d) => (out += d));
  child.stderr.on('data', (d) => (out += d));
  let exited = false;
  const done = new Promise((resolve) =>
    child.on('close', (status, signal) => resolve({ status, signal, out })),
  );
  done.then(() => (exited = true));
  return { child, done, output: () => out, exited: () => exited };
}

// Waits until the mutant gate has written its pid. The marker is the signal that the
// runner is inside the mutant's gate; there is no event to wait on instead. Throws
// when the runner exits first.
async function gatePid(mark, run) {
  for (let i = 0; i < 400; i++) {
    if (run.exited())
      throw new Error(`the runner exited before the mutant gate started:\n${run.output()}`);
    if (existsSync(mark)) {
      const text = readFileSync(mark, 'utf8');
      if (text !== '') return Number(text);
    }
    await sleep(25);
  }
  run.child.kill('SIGKILL');
  throw new Error(`the mutant gate never started:\n${run.output()}`);
}

// Alive and not a zombie. A SIGKILLed orphan is reaped by init, but not instantly.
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
const pgidOf = (pid) => {
  const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
  return Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[2]);
};

describe('a signalled run', { concurrency: true, skip: process.platform !== 'linux' }, () => {
  const variants = [
    { suffix: '', env: {}, scoped: CAPPED },
    { suffix: ' (uncapped)', env: { MUTATION_MEMORY_MAX: 'off' }, scoped: false },
  ];
  for (const [sig, { suffix, env, scoped }] of ['SIGTERM', 'SIGINT'].flatMap((s) =>
    variants.map((v) => [s, v]),
  )) {
    test(`${sig} mid-gate restores the source, kills the gate and re-raises${suffix}`, async () => {
      await withTree([entry({ gate: 'node-test:fx/slow.test.mjs' })], {}, async (dir) => {
        writeFileSync(join(dir, 'fx', 'slow.test.mjs'), SLOW_GATE);
        execFileSync('git', ['add', '-A'], { cwd: dir });
        execFileSync('git', ['commit', '-qm', 'slow gate'], { cwd: dir });
        const mark = join(dir, '..', `${dir.split('/').pop()}.mark`);
        try {
          const run = start(dir, { MARK: mark, ...env });
          const pid = await gatePid(mark, run);
          const inScope = inCapScope(pid, run.child.pid);
          run.child.kill(sig);
          const { status, signal, out } = await run.done;
          const orphan = !(await goneWithin(pid, 2_000));
          if (orphan) process.kill(pid, 'SIGKILL');
          assert.equal(sourceOf(dir), SOURCE, `${sig} left the mutant in the tree:\n${out}`);
          assert.ok(!orphan, `${sig} left the mutant's gate running (pid ${pid}):\n${out}`);
          // Checked after the run is over, so a failure here cannot leave it running.
          assert.equal(
            inScope,
            scoped,
            scoped ? 'the gate did not run in a capped scope' : 'an uncapped gate ran in a scope',
          );
          // Re-raised, so a parent (make, CI, a shell) sees death by that signal.
          assert.deepEqual(
            { status, signal },
            { status: null, signal: sig },
            `the runner did not re-raise ${sig}:\n${out}`,
          );
          assert.match(out, new RegExp(`interrupted by ${sig}`));
        } finally {
          rmSync(mark, { force: true });
        }
      });
    });
  }

  test(
    "SIGTERM stops a gate's process that left its group, with the scope",
    { skip: CAPPED ? false : 'no capped scope here (systemd-run --user --scope)' },
    async () => {
      // A gate can start a process in a session of its own (setsid, a daemonizing
      // server): the group kill misses it, the scope does not.
      const ESCAPES =
        "import { spawn } from 'node:child_process';\n" +
        "import { writeFileSync } from 'node:fs';\n" +
        "import { VALUE } from './src.mjs';\n" +
        "if (VALUE !== 'expected') {\n" +
        "  const c = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 600_000)'], {\n" +
        "    detached: true, stdio: 'ignore' });\n" +
        '  c.unref();\n' +
        '  writeFileSync(process.env.MARK, String(c.pid));\n' +
        '  setTimeout(() => {}, 600_000);\n' +
        '}\n';
      await withTree([entry({ gate: 'node-test:fx/escapes.test.mjs' })], {}, async (dir) => {
        writeFileSync(join(dir, 'fx', 'escapes.test.mjs'), ESCAPES);
        execFileSync('git', ['add', '-A'], { cwd: dir });
        execFileSync('git', ['commit', '-qm', 'escaping gate'], { cwd: dir });
        const mark = join(dir, '..', `${dir.split('/').pop()}.mark`);
        try {
          const run = start(dir, { MARK: mark });
          const pid = await gatePid(mark, run);
          run.child.kill('SIGTERM');
          const { out } = await run.done;
          const orphan = !(await goneWithin(pid, 2_000));
          if (orphan) process.kill(pid, 'SIGKILL');
          assert.ok(!orphan, `a process that left the gate's group outlived SIGTERM:\n${out}`);
        } finally {
          rmSync(mark, { force: true });
        }
      });
    },
  );

  test('a signal during a C mutation leaves the native archives built from the restored source', async () => {
    // The normal path rebuilds them after the last entry; a run stopped mid-entry would
    // otherwise leave an archive built from the mutant for a bare `odin test` to link.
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
            `  printf '%s\\n' '#!/bin/sh' 'echo $$ > "$MARK"; exec sleep 600' > "$out"\n` +
            `else printf '%s\\n' '#!/bin/sh' 'echo "All tests were successful."' > "$out"; fi\n` +
            'chmod +x "$out"\n',
        );
        chmodSync(odin, 0o755);
        const mark = join(dir, '..', `${dir.split('/').pop()}.mark`);
        try {
          const run = start(dir, { ODIN: odin, MARK: mark });
          const pid = await gatePid(mark, run);
          run.child.kill('SIGTERM');
          const { out } = await run.done;
          if (!(await goneWithin(pid, 2_000))) process.kill(pid, 'SIGKILL');
          assert.equal(readFileSync(join(dir, 'fx', 'shim.c'), 'utf8'), 'int x = 1;\n', out);
          assert.equal(
            readFileSync(join(dir, 'native.a'), 'utf8'),
            'int x = 1;\n',
            `a signalled C mutation left its archive behind:\n${out}`,
          );
        } finally {
          rmSync(mark, { force: true });
        }
      },
    );
  });

  test('after a SIGKILL the next run names the leftover mutant and how to restore it', async () => {
    // Nothing runs on SIGKILL. The next run must not read the mutant as an ordinary
    // uncommitted edit ("commit or stash them first" would commit it); it names the file
    // and the entry, and once the file is restored it runs normally again.
    await withTree([entry({ gate: 'node-test:fx/slow.test.mjs' })], {}, async (dir) => {
      writeFileSync(join(dir, 'fx', 'slow.test.mjs'), SLOW_GATE);
      execFileSync('git', ['add', '-A'], { cwd: dir });
      execFileSync('git', ['commit', '-qm', 'slow gate'], { cwd: dir });
      const mark = join(dir, '..', `${dir.split('/').pop()}.mark`);
      try {
        const run = start(dir, { MARK: mark });
        const pid = await gatePid(mark, run);
        const pgid = pgidOf(pid);
        run.child.kill('SIGKILL');
        await run.done;
        // The gate's group outlives a SIGKILLed runner; clean it up here.
        try {
          process.kill(-pgid, 'SIGKILL');
        } catch {
          // gone
        }
        assert.notEqual(sourceOf(dir), SOURCE, 'precondition: SIGKILL left the mutant');

        rmSync(mark, { force: true });
        const next = start(dir, { MARK: mark });
        const { status, out } = await next.done;
        assert.equal(status, 1, out);
        assert.match(
          out,
          /killed while fx\/src\.mjs carried the mutation "fixture dies when VALUE is broken"/,
          'the next run did not name the leftover mutant',
        );
        assert.match(
          out,
          /git checkout -- fx\/src\.mjs/,
          'the next run did not say how to restore',
        );
        assert.doesNotMatch(out, /commit or stash/, 'the next run advised committing a mutant');
        // The file may hold a real later edit instead of the mutant: the refusal names the
        // journal, so that edit can be kept by deleting it rather than checked out over.
        assert.match(
          out,
          /if fx\/src\.mjs now holds your own edit, keep it and delete .*lava-mutation-journal\.json/,
          'the refusal offered no way to keep a real edit',
        );
        // …and every run after it, until the file is restored: a run that stops on the
        // leftover must not discard the journal that names it.
        const again = await start(dir, { MARK: mark }).done;
        assert.match(again.out, /killed while fx\/src\.mjs/, 'a refused run discarded the journal');

        // Restored as advised, the leftover is gone and the run proceeds to its baseline.
        execFileSync('git', ['checkout', '--', 'fx/src.mjs'], { cwd: dir });
        const after = start(dir, { MARK: mark });
        const first = await gatePid(mark, after).catch((err) => err);
        assert.equal(
          typeof first,
          'number',
          `a restored leftover still blocked the next run:\n${first.message}`,
        );
        const p2 = first;
        after.child.kill('SIGTERM');
        const r2 = await after.done;
        if (!(await goneWithin(p2, 2_000))) process.kill(p2, 'SIGKILL');
        assert.match(r2.out, /baseline node-test:fx\/slow\.test\.mjs \.\.\. green/, r2.out);
      } finally {
        rmSync(mark, { force: true });
      }
    });
  });
});
