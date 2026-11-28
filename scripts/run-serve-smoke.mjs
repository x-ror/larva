#!/usr/bin/env node
// `make test-serve` / `make test-serve-smoke`: `lava serve` as an operator runs it,
// stopped by a signal. The Odin tests (`cmd/lava/serve_test.odin`) cover cookies,
// wait=networkidle, external scripts, actions, concurrency, and timeouts in-process;
// this process smoke checks what only a real CLI binary can show: CLI readiness,
// one end-to-end `/render` request, and graceful drain on SIGTERM (in-flight) + SIGINT (idle).
//
// Binds 127.0.0.1 ports, so it is not in `make test`. Needs bin/lava and node, not Chrome.

import { spawn } from 'node:child_process';
import { createServer, get } from 'node:http';
import { join } from 'node:path';
import { ROOT } from './lib/web-oracle.mjs';

const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin/lava');

const PAGES = {
  '/a': '<!doctype html><p id="x">static</p><script>document.getElementById("x").textContent = "js ran";</script>',
  // `load` waits 400 ms for its timer: long enough to be in flight when the signal lands.
  '/slow':
    '<!doctype html><body><script>setTimeout(() => { document.body.id = "slow-done"; }, 400)</script></body>',
};

let served = 0;

const origin = createServer((req, res) => {
  served++;
  const body = PAGES[req.url];
  res.writeHead(body ? 200 : 404, { 'Content-Type': 'text/html; charset=utf-8' });
  res.end(body ?? '');
});
await new Promise((r) => origin.listen(0, '127.0.0.1', r));
const originUrl = `http://127.0.0.1:${origin.address().port}`;

let failed = 0;
const check = (ok, what, detail = '') => {
  console.log(`${ok ? 'PASS' : 'FAIL'} ${what}${ok || !detail ? '' : `\n  ${detail}`}`);
  if (!ok) failed++;
};

for (const signal of ['SIGTERM', 'SIGINT']) {
  const lava = await startLava();

  if (!lava) {
    check(false, `${signal}: lava serve started`, 'no "listening on port" line');
    continue;
  }

  if (signal === 'SIGTERM') {
    const page = await render(lava.port, '/a');
    check(
      page.status === 200 && page.body.includes('<p id="x">js ran</p>'),
      'a request renders the page after its script',
      `${page.status} ${page.headers['x-larva-error'] ?? ''} ${page.body}`,
    );
    const before = served;
    const inflight = render(lava.port, '/slow');
    // Wait bounded for /slow to reach the origin so SIGTERM hits while in flight.
    const waitStart = Date.now();
    while (served === before) {
      if (Date.now() - waitStart > 5000) {
        lava.child.kill('SIGKILL');
        check(false, 'SIGTERM: /slow request reached origin within 5s');
        break;
      }
      await new Promise((r) => setTimeout(r, 5));
    }
    if (served > before) {
      lava.child.kill(signal);
      const slow = await inflight;
      check(
        slow.status === 200 && slow.body.includes('id="slow-done"'),
        'SIGTERM: the request in flight is still answered',
        `${slow.status} ${slow.headers['x-larva-error'] ?? ''} ${slow.body}`,
      );
    } else {
      await inflight;
    }
  } else {
    lava.child.kill(signal);
  }

  const status = await lava.exited;
  check(status === 0, `${signal}: lava serve exits 0`, `exit ${status}\n${lava.stderr()}`);
}

origin.close();
console.log(`serve smoke: ${failed ? `${failed} failed` : 'all passed'}`);
process.exit(failed ? 1 : 0);

// startLava runs `lava serve` on a free port and resolves once it says which.
function startLava() {
  return new Promise((resolve) => {
    const child = spawn(LAVA, ['serve', '--listen', '127.0.0.1:0', '--threads', '2'], {
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    const err = [];
    const exited = new Promise((r) => child.on('close', (status) => r(status)));
    const timer = setTimeout(() => {
      child.kill('SIGKILL');
      resolve(null);
    }, 10_000);
    child.stderr.on('data', (d) => {
      err.push(d);
      const m = /listening on port (\d+)/.exec(Buffer.concat(err).toString());
      if (m) {
        clearTimeout(timer);
        resolve({ child, exited, port: Number(m[1]), stderr: () => Buffer.concat(err).toString() });
      }
    });
    child.on('close', () => {
      clearTimeout(timer);
      resolve(null);
    });
  });
}

function render(port, path, extra = '') {
  const url = encodeURIComponent(originUrl + path);
  return new Promise((resolve) => {
    get(`http://127.0.0.1:${port}/render?url=${url}${extra}`, (res) => {
      const chunks = [];
      res.on('data', (d) => chunks.push(d));
      res.on('end', () =>
        resolve({
          status: res.statusCode,
          headers: res.headers,
          body: Buffer.concat(chunks).toString(),
        }),
      );
    }).on('error', (e) => resolve({ status: 0, headers: {}, body: String(e) }));
  });
}
