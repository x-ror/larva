// Tests for the Window-profile oracle suite's verdict rules and file formats
// (scripts/lib/web-oracle.mjs) and for scripts/run-web-oracle.mjs's exit status. A
// gate script: each rule here is one a broken runner would turn into a silent pass.
// Needs no bin/lava — the CLI test hands the runner a stand-in binary.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import vm from 'node:vm';
import {
  HEADER_END,
  ROOT,
  caseFloor,
  caseOptions,
  chromePage,
  formatExpected,
  formatSnapshot,
  judge,
  jobsFrom,
  lavaPrelude,
  mapPool,
  parseExpected,
  parseKnown,
  readSink,
  recordVerdict,
  suiteProblems,
} from './lib/web-oracle.mjs';
import { runStalled } from './lib/stalled-pipe.mjs';

const ok = (stdout) => ({ stdout, stderr: '', code: 0 });
const KNOWN = { stage: 'S4a', reason: 'node-shaped errors' };

test('a run that prints the recording and exits 0 passes', () => {
  const r = judge({
    name: 'c',
    expected: 'a\nb\n',
    actual: ok('a\nb\n'),
    known: undefined,
    snapshot: null,
  });
  assert.equal(r.verdict, 'pass');
});

test('a mismatch fails and names the first differing line', () => {
  const r = judge({
    name: 'c',
    expected: 'a\nb\n',
    actual: ok('a\nB\n'),
    known: undefined,
    snapshot: null,
  });
  assert.equal(r.verdict, 'fail', 'a case whose output differs from Chrome did not fail');
  assert.match(r.detail, /line 2/);
  assert.match(r.detail, /want: "b"/);
});

test('a missing recording fails rather than skipping', () => {
  const r = judge({
    name: 'c',
    expected: null,
    actual: ok('a\n'),
    known: undefined,
    snapshot: null,
  });
  assert.equal(r.verdict, 'fail', 'a case with no recording did not fail');
  assert.match(r.detail, /no Chrome recording/);
});

test('matching output with a non-zero exit fails: the throw would be a page error', () => {
  const r = judge({
    name: 'c',
    expected: 'a\n',
    actual: { stdout: 'a\n', stderr: 'Uncaught', code: 1 },
    known: undefined,
    snapshot: null,
  });
  assert.equal(r.verdict, 'fail', 'a case that printed the recording and then threw did not fail');
  assert.match(r.detail, /exit code 1/);
});

test('a missing final newline is a difference', () => {
  const r = judge({
    name: 'c',
    expected: 'a\n',
    actual: ok('a'),
    known: undefined,
    snapshot: null,
  });
  assert.equal(r.verdict, 'fail');
});

test('a known gap holds while Lava prints exactly its pinned output', () => {
  const actual = ok('lava says\n');
  const r = judge({
    name: 'c',
    expected: 'chrome says\n',
    actual,
    known: KNOWN,
    snapshot: formatSnapshot(actual),
  });
  assert.equal(r.verdict, 'known');
  assert.match(r.detail, /S4a/);
});

test('a known gap whose Lava output drifts fails', () => {
  const r = judge({
    name: 'c',
    expected: 'chrome says\n',
    actual: ok('lava says something else\n'),
    known: KNOWN,
    snapshot: formatSnapshot(ok('lava says\n')),
  });
  assert.equal(r.verdict, 'fail', 'a known gap whose output drifted did not fail');
  assert.match(r.detail, /drifted/);
});

test('a known gap with a pinned exit code holds only on that exit code', () => {
  const pinned = formatSnapshot({ stdout: '', code: 1 });
  const same = judge({
    name: 'c',
    expected: 'x\n',
    actual: { stdout: '', stderr: '', code: 1 },
    known: KNOWN,
    snapshot: pinned,
  });
  const other = judge({
    name: 'c',
    expected: 'x\n',
    actual: ok(''),
    known: KNOWN,
    snapshot: pinned,
  });
  assert.equal(same.verdict, 'known');
  assert.equal(other.verdict, 'fail');
});

test('a known gap without a pinned output fails', () => {
  const r = judge({ name: 'c', expected: 'x\n', actual: ok('y\n'), known: KNOWN, snapshot: null });
  assert.equal(r.verdict, 'fail');
  assert.match(r.detail, /update-known/);
});

test('a known gap that now matches Chrome fails until its entry is removed', () => {
  const r = judge({
    name: 'c',
    expected: 'x\n',
    actual: ok('x\n'),
    known: KNOWN,
    snapshot: formatSnapshot(ok('y\n')),
  });
  assert.equal(r.verdict, 'fail');
  assert.match(r.detail, /remove the entry/);
});

test('parseKnown requires a known stage and a reason, once per case', () => {
  const m = parseKnown('# comment\n\na S4b: why\nb unplanned: because\n');
  assert.deepEqual([...m.keys()], ['a', 'b']);
  assert.equal(m.get('a').stage, 'S4b');
  assert.throws(() => parseKnown('a S4b:\n'), /no reason/);
  assert.throws(() => parseKnown('a later: someday\n'), /stage 'later'/);
  assert.throws(() => parseKnown('a\n'), /want/);
  assert.throws(() => parseKnown('a S4b: x\na S4c: y\n'), /twice/);
});

test('a recording round-trips its header and output, and a header-less file is refused', () => {
  const meta = { chrome: 'Google Chrome 1.2.3', date: '2026-01-01', runs: 3, command: 'x' };
  const text = formatExpected(meta, 'out\nno newline at end');
  const parsed = parseExpected(text);
  assert.equal(parsed.header.chrome, 'Google Chrome 1.2.3');
  assert.equal(parsed.output, 'out\nno newline at end');
  assert.throws(() => parseExpected('out\n'), /header end/);
  assert.throws(() => parseExpected('# date: x\n' + HEADER_END + 'out\n'), /chrome version/);
});

test('the Lava prelude is one line, so a case keeps its own line numbers', () => {
  const p = lavaPrelude('http://127.0.0.1:1');
  assert.equal(p.includes('\n'), false);
  assert.match(p, /var print = /);
  assert.match(p, /var ORIGIN = "http:\/\/127\.0\.0\.1:1"/);
});

test('caseOptions reads the real-time and slow directives and defaults to neither', () => {
  assert.deepEqual(caseOptions('// x\n// web-oracle: real-time 1500\ncode();\n'), {
    realTimeMs: 1500,
    slow: false,
  });
  assert.deepEqual(caseOptions('// web-oracle: slow\ncode();\n'), { realTimeMs: 0, slow: true });
  assert.deepEqual(caseOptions('code(); // web-oracle: slow later\n'), {
    realTimeMs: 0,
    slow: false,
  });
  assert.deepEqual(caseOptions('code();\n'), { realTimeMs: 0, slow: false });
});

test('suiteProblems reports orphans: a gap with no case, a recording or pin with no case', () => {
  const dir = mkdtempSync(join(tmpdir(), 'web-oracle-test-'));
  try {
    const cases = join(dir, 'cases');
    const known = join(dir, 'known');
    mkdirSync(cases);
    mkdirSync(known);
    writeFileSync(join(cases, 'gone.expected'), '');
    writeFileSync(join(known, 'unlisted.lava'), '');
    const problems = suiteProblems(['here'], new Map([['missing', KNOWN]]), cases, known);
    assert.equal(problems.length, 3, problems.join('\n'));
    assert.match(problems.join('\n'), /missing, which has no case/);
    assert.match(problems.join('\n'), /gone\.expected has no case/);
    assert.match(problems.join('\n'), /unlisted\.lava has no known-gaps/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// The CLI end to end with a stand-in for bin/lava that prints nothing: every selected
// case is a mismatch, so the runner must exit non-zero and count it as a failure.
test('the runner exits non-zero when a case does not match its recording', () => {
  const dir = mkdtempSync(join(tmpdir(), 'web-oracle-cli-'));
  try {
    const fake = join(dir, 'lava');
    writeFileSync(fake, '#!/bin/sh\nexit 0\n');
    chmodSync(fake, 0o755);
    const r = spawnSync(
      process.execPath,
      [join(ROOT, 'scripts/run-web-oracle.mjs'), 'harness-print'],
      {
        cwd: ROOT,
        encoding: 'utf8',
        env: { ...process.env, LAVA_BIN: fake },
        timeout: 30_000,
      },
    );
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(r.stdout, /FAIL harness-print/);
    assert.match(r.stdout, /0 pass, 0 known, 1 fail/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// --- the worker pool both oracle runners share ---------------------------------------

// A task that holds its slot until `release` is called, so the test decides when each
// one finishes instead of racing a timer against the pool.
function gate() {
  let release;
  const done = new Promise((r) => (release = r));
  return { done, release };
}

test('mapPool runs at most `jobs` tasks at once, and reaches that width', async () => {
  const gates = Array.from({ length: 7 }, gate);
  let running = 0;
  let widest = 0;
  const pool = mapPool([0, 1, 2, 3, 4, 5, 6], 3, async (i) => {
    running++;
    widest = Math.max(widest, running);
    await gates[i].done;
    running--;
    return i;
  });
  // Let every task that can start, start; then release them one at a time.
  for (const g of gates) {
    await new Promise((r) => setImmediate(r));
    assert.ok(running <= 3, `${running} tasks ran at once with jobs = 3`);
    g.release();
  }
  await pool;
  assert.equal(widest, 3, 'the pool never ran 3 tasks at once');
});

test('mapPool answers in item order whatever order the tasks finish in', async () => {
  const gates = Array.from({ length: 5 }, gate);
  const pool = mapPool(['a', 'b', 'c', 'd', 'e'], 5, async (x, i) => {
    await gates[i].done;
    return x + i;
  });
  // Finish last-first: a pool that collects in completion order answers e4..a0.
  for (let i = gates.length - 1; i >= 0; i--) {
    await new Promise((r) => setImmediate(r));
    gates[i].release();
  }
  assert.deepEqual(await pool, ['a0', 'b1', 'c2', 'd3', 'e4'], 'the results are not in item order');
});

test('jobsFrom takes a positive integer, falls back when unset, and refuses anything else', () => {
  assert.equal(jobsFrom(undefined, 6), 6);
  assert.equal(jobsFrom('', 6), 6);
  assert.equal(jobsFrom('3', 6), 3);
  for (const bad of ['0', '-1', '2.5', 'many', '4x']) {
    assert.throws(() => jobsFrom(bad, 6), /a positive integer/, `jobsFrom accepted '${bad}'`);
  }
});

// --- the recorder's side: what may become an oracle ---------------------------------

test('recordVerdict keeps an output only when every run printed it and none erred', () => {
  const run = (out, err = '') => ({ out, err });
  assert.deepEqual(recordVerdict([run('a\n'), run('a\n'), run('a\n')]), { output: 'a\n' });
  assert.match(
    recordVerdict([run('a\n'), run('a\n', 'error: boom\n')]).error,
    /page error in run 2/,
  );
  assert.match(recordVerdict([run('a\n'), run('b\n')]).error, /run 2 differs .*flaky/);
  assert.match(recordVerdict([run(null)]).error, /no #out/);
  assert.match(recordVerdict([]).error, /no run/);
});

// The Chrome shim, run for real: its inline script executes in a vm against just
// enough DOM to hold two text nodes, then the sinks are serialized the way
// --dump-dom does and read back through readSink. Pins the trailing newline, the
// UTF-8/base64 round-trip, and that a page error and an unhandled rejection land in
// #err, which the recorder refuses.
function runShim() {
  const html = chromePage('x');
  const script = /<script>([\s\S]*?)<\/script>/.exec(html)[1];
  class CharacterData {
    constructor() {
      this.data = '';
    }
    appendData(s) {
      this.data += s;
    }
  }
  const nodes = {};
  const handlers = {};
  const ctx = {
    TextEncoder,
    btoa,
    CharacterData,
    location: { origin: 'http://127.0.0.1:1' },
    addEventListener: (type, fn) => (handlers[type] = fn),
    document: {
      createTextNode: () => new CharacterData(),
      getElementById: (id) => ({ appendChild: (n) => (nodes[id] = n) }),
    },
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  const dom = () => `<pre id="out">${nodes.out.data}</pre><pre id="err">${nodes.err.data}</pre>`;
  return { ctx, handlers, dom };
}

test('the Chrome shim prints String(value) and a newline per call, as UTF-8 through base64', () => {
  const { ctx, dom } = runShim();
  ctx.print('h\u00e9llo \u2615 \ud83d\ude00');
  ctx.print(42);
  ctx.print('lone \ud800');
  assert.equal(
    readSink(dom(), 'out'),
    'h\u00e9llo \u2615 \ud83d\ude00\n42\nlone \ufffd\n',
    'the sink did not decode its base64 as UTF-8',
  );
  assert.equal(readSink(dom(), 'err'), '');
  assert.equal(ctx.ORIGIN, 'http://127.0.0.1:1');
});

test('the Chrome shim records a page error and an unhandled rejection in #err', () => {
  const { handlers, dom } = runShim();
  assert.equal(typeof handlers.error, 'function', 'the shim registered no page-error listener');
  handlers.error({ message: 'Uncaught boom' });
  handlers.unhandledrejection({ reason: 'nope' });
  assert.equal(
    readSink(dom(), 'err'),
    'error: Uncaught boom\nunhandled rejection: nope\n',
    'the page-error listeners did not feed #err',
  );
  assert.equal(readSink('<pre id="out"></pre>', 'err'), null);
});

// --- the runner's whole-suite rules, through the CLI ---------------------------------

const REAL_FLOOR = JSON.parse(readFileSync(join(ROOT, 'runtime/gates/case-counts.json'), 'utf8'))
  .suites['tests/web/cases'].min;
// The floor every verdict case runs at. A suite at the real floor is 118 stand-in lava
// runs per case; the rules below need a handful, so the throwaway suite lowers the
// floor through ORACLE_CASE_FLOOR (lib caseFloor), and the two cases that ARE about
// the floor run without it.
const FLOOR = 6;
// The pipe case keeps the real floor's count: lib/stalled-pipe.mjs resolves on the
// child's close, and a report small enough to fit the pipe and the stream's buffer lets
// the runner exit while the reader is stalled — the DOM case failed that way at 40
// cases (160 KiB) and passed at 60 (one run each, 16 cores). Not worth shaving.
const PIPE_CASES = REAL_FLOOR;

// caseFloor reads its env at call time, so the cases can set and restore it.
function withEnv(vars, fn) {
  const saved = Object.fromEntries(Object.keys(vars).map((k) => [k, process.env[k]]));
  for (const [k, v] of Object.entries(vars)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  try {
    return fn();
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  }
}

test('ORACLE_CASE_FLOOR lowers the floor only for a throwaway suite', () => {
  const real = { WEB_ORACLE_SUITE: undefined, DOM_ORACLE_SUITE: undefined };
  withEnv({ ...real, ORACLE_CASE_FLOOR: '3' }, () => {
    assert.equal(caseFloor(), REAL_FLOOR, 'ORACLE_CASE_FLOOR lowered the floor of the real suite');
  });
  withEnv({ ...real, WEB_ORACLE_SUITE: '/nonexistent', ORACLE_CASE_FLOOR: '3' }, () => {
    assert.equal(caseFloor(), 3, 'a throwaway web suite did not take its own floor');
  });
  withEnv({ ...real, DOM_ORACLE_SUITE: '/nonexistent', ORACLE_CASE_FLOOR: '3' }, () => {
    assert.equal(
      caseFloor('tests/dom/cases'),
      3,
      'a throwaway dom suite did not take its own floor',
    );
  });
  // Only a runner's OWN suite override unlocks its floor: with the other suite's
  // variable set, the runner still reads the real cases and must keep the real floor.
  withEnv({ ...real, DOM_ORACLE_SUITE: '/nonexistent', ORACLE_CASE_FLOOR: '3' }, () => {
    assert.equal(
      caseFloor(),
      REAL_FLOOR,
      'DOM_ORACLE_SUITE lowered the floor of the real web suite',
    );
  });
  withEnv({ ...real, WEB_ORACLE_SUITE: '/nonexistent', ORACLE_CASE_FLOOR: '3' }, () => {
    assert.notEqual(
      caseFloor('tests/dom/cases'),
      3,
      'WEB_ORACLE_SUITE lowered the floor of the real dom suite',
    );
  });
  // Anything but a positive integer keeps the real floor rather than reading as 0.
  for (const bad of ['', '0', '-1', '2.5', 'x']) {
    withEnv({ ...real, WEB_ORACLE_SUITE: '/nonexistent', ORACLE_CASE_FLOOR: bad }, () => {
      assert.equal(caseFloor(), REAL_FLOOR, `ORACLE_CASE_FLOOR=${JSON.stringify(bad)} was taken`);
    });
  }
});

// A throwaway suite of `count` cases whose recording is 'x\n', and a stand-in lava
// that prints exactly that: every case passes, so only suite-level rules can fail.
// Returns the suite's directory and the runner's environment; the caller removes it.
// `floor` is the suite's ORACLE_CASE_FLOOR; null runs it at the real one.
function makeSuite(count, extra, lava = "#!/bin/sh\nprintf 'x\\n'\n", floor = FLOOR) {
  const dir = mkdtempSync(join(tmpdir(), 'web-oracle-suite-'));
  const cases = join(dir, 'cases');
  mkdirSync(cases);
  mkdirSync(join(dir, 'known'));
  writeFileSync(join(dir, 'known-gaps.txt'), '# none\n');
  const meta = { chrome: 'Google Chrome 0', date: 'd', runs: 3, command: 'c' };
  for (let i = 0; i < count; i++) {
    writeFileSync(join(cases, `t-${i}.js`), "print('x');\n");
    writeFileSync(join(cases, `t-${i}.expected`), formatExpected(meta, 'x\n'));
  }
  if (extra) extra(dir);
  const fake = join(dir, 'lava');
  writeFileSync(fake, lava);
  chmodSync(fake, 0o755);
  const env = { ...process.env, LAVA_BIN: fake, WEB_ORACLE_SUITE: dir };
  delete env.ORACLE_CASE_FLOOR;
  if (floor !== null) env.ORACLE_CASE_FLOOR = String(floor);
  return { dir, env };
}

function runSuite(count, extra, lava, floor) {
  const { dir, env } = makeSuite(count, extra, lava, floor);
  try {
    return spawnSync(process.execPath, [join(ROOT, 'scripts/run-web-oracle.mjs')], {
      cwd: ROOT,
      encoding: 'utf8',
      env,
      timeout: 60_000,
    });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('a clean throwaway suite at the floor passes', () => {
  const r = runSuite(REAL_FLOOR, null, undefined, null);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, new RegExp(`${REAL_FLOOR} pass, 0 known, 0 fail`));
});

// The mutation gate reads the report through a pipe; process.exit() used to drop the
// part still queued on it (see the same test in run-dom-oracle.test.mjs). Read through
// a stalled reader (lib/stalled-pipe.mjs), so the queue is certain rather than likely:
// through spawnSync this test was a coin toss (#177).
test('a long failing run reaches a pipe whole: every FAIL line and the summary', async () => {
  // Each run prints 4 KiB of stderr, which lands in its failure's detail.
  // Each run also appends a byte to PIPE_TEST_RUNS, so the test can see how many runs
  // had finished when the report's first byte arrived.
  const noisy =
    "#!/bin/sh\nprintf x >> \"$PIPE_TEST_RUNS\"\nhead -c 4096 /dev/zero | tr '\\0' x >&2\nprintf 'y\\n'\n";
  const { dir, env } = makeSuite(PIPE_CASES, null, noisy);
  const runs = join(dir, 'runs');
  let r;
  try {
    r = await runStalled([join(ROOT, 'scripts/run-web-oracle.mjs')], {
      cwd: ROOT,
      env: { ...env, PIPE_TEST_RUNS: runs },
      stallMs: 500,
      atFirstChunk: () => (existsSync(runs) ? readFileSync(runs).length : 0),
    });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  assert.equal(
    r.atFirstChunk,
    PIPE_CASES,
    `the stalled-reader premise broke: the runner printed before all ${PIPE_CASES} lava runs finished, so the stall no longer guarantees a queue`,
  );
  assert.equal(r.status, 1, r.stderr);
  for (let i = 0; i < PIPE_CASES; i++) {
    assert.match(r.stdout, new RegExp(`^FAIL t-${i}$`, 'm'));
  }
  assert.match(r.stdout, new RegExp(`web oracle: 0 pass, 0 known, ${PIPE_CASES} fail\\n$`));
});

// WEB_ORACLE_JOBS reaches the runner, and the report stays in case order: each run of
// the stand-in lava marks itself running in a directory, records how many were running
// at its start, and the cases sort so that the FIRST holds its slot longest — a runner
// that printed in completion order would list it last.
test("WEB_ORACLE_JOBS sets the runner's width, and the report stays in case order", () => {
  const lava = [
    '#!/bin/sh',
    'f=$(basename "$3" .js)',
    'touch "$POOL_DIR/run.$f"',
    'ls "$POOL_DIR" | grep -c "^run\\." >> "$POOL_DIR/widths"',
    'case $f in t-0) sleep 0.3 ;; *) sleep 0.05 ;; esac',
    'rm "$POOL_DIR/run.$f"',
    "printf 'y\\n'",
    '',
  ].join('\n');
  const { dir, env } = makeSuite(24, null, lava);
  const pool = join(dir, 'pool');
  mkdirSync(pool);
  let r;
  try {
    r = spawnSync(process.execPath, [join(ROOT, 'scripts/run-web-oracle.mjs')], {
      cwd: ROOT,
      encoding: 'utf8',
      env: { ...env, WEB_ORACLE_JOBS: '4', POOL_DIR: pool },
      timeout: 60_000,
    });
    const widths = readFileSync(join(pool, 'widths'), 'utf8').trim().split('\n').map(Number);
    assert.equal(Math.max(...widths), 4, `widths seen: ${widths}`);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  assert.equal(r.status, 1, r.stderr);
  const order = [...r.stdout.matchAll(/^FAIL (t-\d+)$/gm)].map((m) => m[1]);
  assert.deepEqual(order, [...order].sort(), 'the FAIL lines are not in case order');
  assert.equal(order[0], 't-0');
});

// A `// web-oracle: slow` case starts before the rest, so the pool's wall time is
// not its start plus its length: the stand-in lava logs the order runs START in, at
// width 1 so that order is exact, and the report is still in case order.
test('a slow case starts first, and the report stays in case order', () => {
  const lava = '#!/bin/sh\nbasename "$3" .js >> "$START_LOG"\nprintf \'y\\n\'\n';
  const { dir, env } = makeSuite(
    FLOOR,
    (d) => writeFileSync(join(d, 'cases', 't-4.js'), "// web-oracle: slow\nprint('x');\n"),
    lava,
  );
  const log = join(dir, 'starts');
  let r;
  let starts;
  try {
    r = spawnSync(process.execPath, [join(ROOT, 'scripts/run-web-oracle.mjs')], {
      cwd: ROOT,
      encoding: 'utf8',
      env: { ...env, WEB_ORACLE_JOBS: '1', START_LOG: log },
      timeout: 60_000,
    });
    starts = readFileSync(log, 'utf8').trim().split('\n');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  assert.equal(r.status, 1, r.stderr);
  assert.equal(starts[0], 't-4', `the slow case did not start first: ${starts.slice(0, 3)}`);
  const order = [...r.stdout.matchAll(/^FAIL (t-\d+)$/gm)].map((m) => m[1]);
  assert.equal(order.length, FLOOR);
  assert.deepEqual(order, [...order].sort(), 'the FAIL lines are not in case order');
});

test('an orphaned pin fails the run even when every case passes', () => {
  const r = runSuite(FLOOR, (dir) => writeFileSync(join(dir, 'known', 'zzz.lava'), '# exit 0\n'));
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /FAIL tests\/web\/known\/zzz\.lava has no known-gaps\.txt entry/);
  assert.match(r.stdout, new RegExp(`${FLOOR} pass, 0 known, 1 fail`));
});

test('a suite below the case-count floor fails before running anything', () => {
  const r = runSuite(REAL_FLOOR - 1, null, undefined, null);
  assert.equal(
    r.status,
    1,
    `a suite below the case-count floor did not fail:\n${r.stdout + r.stderr}`,
  );
  assert.match(r.stdout + r.stderr, /case-count/);
  assert.doesNotMatch(r.stdout, /pass, 0 known/);
});
