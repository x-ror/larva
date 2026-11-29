// stdout/stderr must not drop bytes on a NON-BLOCKING fd.
//
// This is a node:test rather than an oracle case because the condition cannot be set up
// from inside the script under test: it needs the PARENT to hand the child a pipe with
// O_NONBLOCK already set. That is not exotic — a process manager, an editor's task
// runner or a CI harness can all do it, and the child inherits it.
//
// What made it invisible: with an ordinary shell pipe (blocking) a 1 MB write is
// delivered intact, so every casual check passes. Only the non-blocking case loses data,
// and it loses it SILENTLY — the process exits 0 having written a fraction of the bytes.
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin', 'lava');
const DIR = mkdtempSync(join(tmpdir(), 'lava-stdio-'));

after(() => rmSync(DIR, { recursive: true, force: true }));

// Drive the child through a pipe whose write end is non-blocking. node's own child_process
// gives us a blocking pipe, so the flag is set on the fd we hand over.
function runWithNonBlockingStdout(script, label, argv) {
  return new Promise((resolve, reject) => {
    let args = argv;
    if (!args) {
      const file = join(DIR, `w-${label}.js`);
      writeFileSync(file, script);
      args = ['run', file];
    }
    // `stdbuf`-free approach: a python shim owns the pipe so it can set O_NONBLOCK, then
    // reads everything back. Wait until the pipe fills (EAGAIN guaranteed) instead of draining
    // immediately or sleeping a blind 1s.
    const shim = `
import fcntl, hashlib, os, select, struct, subprocess, sys, time
r, w = os.pipe()
pipe_sz = 65536
try:
    fcntl.fcntl(r, 1031, 4096)  # F_SETPIPE_SZ on Linux: page-sized pipe forces immediate EAGAIN
    pipe_sz = fcntl.fcntl(r, 1032)  # F_GETPIPE_SZ
except OSError:
    pass
os.set_blocking(w, False)
os.set_blocking(r, True)
p = subprocess.Popen(sys.argv[1:], stdout=w, stderr=subprocess.PIPE)
os.close(w)
deadline = time.monotonic() + 1.0
prev = -1
stable = 0
while time.monotonic() < deadline:
    try:
        avail = struct.unpack('i', fcntl.ioctl(r, 0x541B, b'\\x00\\x00\\x00\\x00'))[0]
    except OSError:
        time.sleep(0.05)
        break
    if avail >= pipe_sz:
        break
    if p.poll() is not None and avail == prev:
        break
    if avail > 0 and avail == prev:
        stable += 1
        if stable >= 5:
            break
    else:
        stable = 0
    prev = avail
    time.sleep(0.002)
got = 0
h = hashlib.sha256()
while True:
    rl, _, _ = select.select([r], [], [], 20)
    if not rl:
        print("TIMEOUT"); os.close(r); p.kill(); sys.exit(0)
    chunk = os.read(r, 65536)
    if not chunk: break
    got += len(chunk); h.update(chunk)
os.close(r)
try:
    p.wait(timeout=20)
except subprocess.TimeoutExpired:
    p.kill(); print("TIMEOUT"); sys.exit(0)
stderr = p.stderr.read().decode('utf-8', 'replace')
p.stderr.close()
if stderr:
    sys.stderr.write(stderr)
print(f"{p.returncode} {got} {h.hexdigest()}")
`;
    const child = spawn('python3', ['-c', shim, LAVA, ...args], {
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    let err = '';
    child.stdout.on('data', (d) => (out += d));
    child.stderr.on('data', (d) => (err += d));
    child.on('error', reject);
    child.on('close', () => {
      const text = out.trim();
      if (text === 'TIMEOUT') {
        return reject(new Error(`child hung: shim timed out${err ? `\nstderr: ${err}` : ''}`));
      }
      const m = /^(\d+) (\d+) ([0-9a-f]{64})$/.exec(text);
      if (!m) {
        return reject(
          new Error(
            `shim produced no usable result: ${JSON.stringify(text)}${err ? `\nstderr: ${err}` : ''}`,
          ),
        );
      }
      resolve({ code: Number(m[1]), got: Number(m[2]), sha: m[3], stderr: err });
    });
  });
}

function sha256(s) {
  return createHash('sha256').update(s).digest('hex');
}

// ~290 KiB non-repeating payload: forces multiple EAGAIN retries past a 64 KiB pipe AND
// ensures SHA-256 detects any dropped, duplicated, or reordered span.
const BIG_LINES = Array.from(
  { length: 10000 },
  (_, i) => `chunk-${String(i).padStart(5, '0')}-0123456789abcdef`,
).join('\n');

test(
  'console.log delivers a non-repeating 290 KiB payload in exact order on non-blocking stdout',
  { concurrency: true },
  async () => {
    const want = BIG_LINES + '\n';
    const { code, got, sha, stderr } = await runWithNonBlockingStdout(
      `console.log(${JSON.stringify(BIG_LINES)});\n`,
      'console-big',
    );
    assert.equal(code, 0, `child failed: ${stderr}`);
    assert.equal(
      got,
      Buffer.byteLength(want),
      `payload must round-trip exactly: expected ${Buffer.byteLength(want)} bytes, got ${got}`,
    );
    assert.equal(sha, sha256(want), 'payload must round-trip exactly');
  },
);

// The CLI's own writers, which are a different path from console.log: `lava eval` prints
// through print_result, not through the JS console binding.
test(
  'lava eval prints its whole non-repeating result on a non-blocking stdout',
  { concurrency: true },
  async () => {
    const { code, got, sha, stderr } = await runWithNonBlockingStdout(null, 'eval-big', [
      'eval',
      `Array.from({ length: 12000 }, (_, i) => String(i).padStart(5, '0') + '-abcdefghijklmnopq').join('')`,
    ]);
    const want =
      Array.from(
        { length: 12000 },
        (_, i) => `${String(i).padStart(5, '0')}-abcdefghijklmnopq`,
      ).join('') + '\n';
    assert.equal(code, 0, `child failed: ${stderr}`);
    assert.equal(
      got,
      Buffer.byteLength(want),
      `expected ${Buffer.byteLength(want)} bytes, got ${got}`,
    );
    assert.equal(sha, sha256(want), 'eval output must round-trip without drops or copies');
  },
);

test(
  'many small writes on a non-blocking stdout are all delivered in order',
  { concurrency: true },
  async () => {
    // No single write exceeds the pipe buffer, so EAGAIN fires once the total fills it.
    const n = 20000;
    let want = '';
    for (let i = 0; i < n; i++) want += `${i} abcdefghij\n`;
    const { code, got, sha, stderr } = await runWithNonBlockingStdout(
      `for (let i = 0; i < ${n}; i++) console.log(i + ' abcdefghij');\n`,
      'many-small',
    );
    assert.equal(code, 0, `child failed: ${stderr}`);
    assert.equal(
      got,
      Buffer.byteLength(want),
      `expected ${Buffer.byteLength(want)} bytes, got ${got}`,
    );
    assert.equal(sha, sha256(want), 'small writes must round-trip cleanly');
  },
);
