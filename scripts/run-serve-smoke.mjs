#!/usr/bin/env node
// `make test-serve`'s process half: `lava serve` as an operator runs it, stopped by a
// signal. The Odin tests (cmd/lava/serve_test.odin) drive the server in-process and stop
// it through server_stop; what they cannot reach is the CLI around it — the flags, the
// SIGTERM handler's self-pipe (pkg/adapters serve_stop_on_signals) and the exit code.
//
// Checks, against a node fixture origin on 127.0.0.1:
//   1. a request renders (the inline script's DOM write is in the body), and so does a
//      page whose only script is an external one fetched from the origin (`/ext`); a
//      `wait=networkidle` request has what an SPA fetched after load, and waits for a
//      slow script inserted at load (`/late`);
//   2. SIGTERM while a request is in flight: that request is still answered 200, and the
//      process exits 0 once it has been;
//   3. SIGINT on an idle server exits 0 as well;
//   4. a session carries a cookie set on one request to the next — on its document and
//      on its `<script src>` requests — and the captured cookies header lists it;
//   5. an `actions` list clicks a counter (CSS and XPath), fills an input echoed on
//      change and waits for an element the click inserts late, with each action's
//      result in X-Larva-Actions.
//
// Binds 127.0.0.1 ports, so it is not in `make test`. Needs bin/lava and node, not Chrome.

import { spawn } from 'node:child_process';
import { createServer, get } from 'node:http';
import { join } from 'node:path';
import { ROOT } from './lib/web-oracle.mjs';

const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin/lava');

const PAGES = {
  '/a': '<!doctype html><p id="x">static</p><script>document.getElementById("x").textContent = "js ran";</script>',
  // The DOM write comes from /ext.js, fetched over the network as a parser-blocking script.
  '/ext': '<!doctype html><p id="x">static</p><script src="/ext.js"></script>',
  // `load` waits 400 ms for its timer: long enough to be in flight when the signal lands.
  '/slow':
    '<!doctype html><body><script>setTimeout(() => { document.body.id = "slow-done"; }, 400)</script></body>',
  // An SPA under a perpetual timer: only a network-idle wait captures what its fetch got.
  '/spa':
    '<!doctype html><body><p id="out">empty</p><script>setInterval(() => {}, 20);' +
    'addEventListener("load", () => fetch("/data").then((r) => r.text()).then((t) => {' +
    'document.getElementById("out").textContent = t; }));</script></body>',
  '/data': 'fetched',
  // The actions DSL's page: a click increments #n and inserts #late 50 ms later; the
  // input's change echoes its value.
  '/counter':
    '<!doctype html><body><button id="b">+</button><p id="n">0</p><input id="q"><p id="e"></p><script>' +
    'let n = 0; const $ = (id) => document.getElementById(id);' +
    '$("b").addEventListener("click", () => { $("n").textContent = String(++n); setTimeout(() => {' +
    'if (!$("late")) { const d = document.createElement("p"); d.id = "late"; document.body.appendChild(d); } }, 50); });' +
    '$("q").addEventListener("change", () => { $("e").textContent = $("q").value; });</script></body>',
  // A script inserted at load, under a perpetual timer: only its fetch holds a
  // network-idle wait, and /late.js answers after the quiet window would have closed.
  '/late':
    '<!doctype html><body><p id="out">empty</p><script>setInterval(() => {}, 20);' +
    'addEventListener("load", () => { const s = document.createElement("script");' +
    's.src = "/late.js"; document.body.appendChild(s); });</script></body>',
};

let served = 0;
const SCRIPTS = {
  '/ext.js': 'document.getElementById("x").textContent = "external js ran";',
  '/late.js': 'document.getElementById("out").textContent = "late js ran";',
};

const origin = createServer((req, res) => {
  // A session's cookie on a `<script src>` request: /whoami's script writes what its
  // request carried, which document.cookie cannot show (sid is HttpOnly).
  if (req.url === '/sid.js') {
    res.writeHead(200, { 'Content-Type': 'text/javascript' });
    res.end(
      `document.getElementById("s").textContent = ${JSON.stringify(req.headers.cookie ?? '')};`,
    );
    return;
  }
  if (SCRIPTS[req.url] !== undefined) {
    res.writeHead(200, { 'Content-Type': 'text/javascript' });
    setTimeout(() => res.end(SCRIPTS[req.url]), req.url === '/late.js' ? 300 : 0);
    return;
  }
  served++;
  if (req.url === '/login') {
    res.writeHead(200, { 'Content-Type': 'text/html', 'Set-Cookie': 'sid=s1; Path=/; HttpOnly' });
    res.end('<!doctype html>');
    return;
  }
  if (req.url === '/whoami') {
    res.writeHead(200, { 'Content-Type': 'text/html' });
    res.end(
      `<!doctype html><p id="c">${req.headers.cookie ?? ''}</p><p id="s"></p>` +
        '<script src="/sid.js"></script>',
    );
    return;
  }
  const body = PAGES[req.url];
  res.writeHead(body ? 200 : 404, { 'Content-Type': 'text/html; charset=utf-8' });
  // /data answers late, so the SPA's request is in flight across several of its ticks.
  setTimeout(() => res.end(body ?? ''), req.url === '/data' ? 100 : 0);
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
    const ext = await render(lava.port, '/ext');
    check(
      ext.status === 200 && ext.body.includes('<p id="x">external js ran</p>'),
      'a page whose script is fetched from the origin renders after it ran',
      `${ext.status} ${ext.headers['x-larva-error'] ?? ''} ${ext.body}`,
    );
    const login = await render(lava.port, '/login', '&session=s');
    check(
      login.status === 200 &&
        /"name":"sid".*"httpOnly":true/.test(login.headers['x-larva-cookies'] ?? ''),
      'the captured cookies header lists the HttpOnly cookie a response set',
      `${login.status} ${login.headers['x-larva-cookies'] ?? ''}`,
    );
    const whoami = await render(lava.port, '/whoami', '&session=s');
    check(
      whoami.body.includes('<p id="c">sid=s1</p>'),
      "a session's next request sends the cookie",
      `${whoami.status} ${whoami.body}`,
    );
    check(
      whoami.body.includes('<p id="s">sid=s1</p>'),
      "a session's page sends the cookie on its <script src> request",
      `${whoami.status} ${whoami.body}`,
    );
    const spa = await render(lava.port, '/spa', '&wait=networkidle&idle_ms=200');
    check(
      spa.status === 200 && spa.body.includes('<p id="out">fetched</p>'),
      'wait=networkidle captures what the page fetched after load, timers running',
      `${spa.status} ${spa.headers['x-larva-error'] ?? ''} ${spa.body}`,
    );
    const late = await render(lava.port, '/late', '&wait=networkidle&idle_ms=100');
    check(
      late.status === 200 && late.body.includes('<p id="out">late js ran</p>'),
      'wait=networkidle waits for a script fetch longer than its quiet window',
      `${late.status} ${late.headers['x-larva-error'] ?? ''} ${late.body}`,
    );
    const actions = [
      { type: 'click', selector: '#b' },
      { type: 'click', selector: 'xpath=//button[@id="b"]' },
      { type: 'fill', selector: '#q', text: 'hi' },
      { type: 'waitFor', selector: '#late', timeout: 2000 },
      { type: 'eval', script: 'return document.getElementById("n").textContent' },
    ];
    const acted = await render(
      lava.port,
      '/counter',
      `&actions=${encodeURIComponent(JSON.stringify(actions))}`,
    );
    check(
      acted.status === 200 &&
        acted.body.includes('<p id="n">2</p>') &&
        acted.body.includes('<p id="e">hi</p>') &&
        acted.body.includes('<p id="late">') &&
        acted.headers['x-larva-actions'] ===
          '[{"type":"click","ok":true},{"type":"click","ok":true},{"type":"fill","ok":true},' +
            '{"type":"waitFor","ok":true},{"type":"eval","ok":true,"value":"2"}]',
      'actions click, fill and wait for a late element, each result in the header',
      `${acted.status} ${acted.headers['x-larva-error'] ?? ''} ${acted.headers['x-larva-actions'] ?? ''} ${acted.body}`,
    );
    const before = served;
    const inflight = render(lava.port, '/slow');
    // Past navigation before the signal, so the request has been admitted.
    while (served === before) await new Promise((r) => setTimeout(r, 5));
    lava.child.kill(signal);
    const slow = await inflight;
    check(
      slow.status === 200 && slow.body.includes('id="slow-done"'),
      'SIGTERM: the request in flight is still answered',
      `${slow.status} ${slow.headers['x-larva-error'] ?? ''} ${slow.body}`,
    );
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
