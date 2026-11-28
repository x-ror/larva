#!/usr/bin/env node
// Request-header recorder (#8), the sibling of record-tls-hello.mjs and
// record-h2-preface.mjs. Serves one page to headless Chrome from a local TLS listener
// and records, for every request the page makes, the header fields Chrome sent — names,
// order and values, pseudo-fields included on HTTP/2 — keyed by what the request was:
// the navigation, a classic `<script src>`, fetch() in each mode and site relation, a
// POST with a body, an XMLHttpRequest. With --record it writes them to
// tests/headers/chrome-158-linux.<protocol>.json, which cmd/lava/request_headers_test.odin
// compares the headers Larva sends for the same requests against.
//
//   node scripts/record-request-headers.mjs [--record] [--chrome=google-chrome]
//
// After the page's own requests it navigates (#13), so the navigations a page starts are
// recorded beside the one the user typed: `location.href` to the same origin
// (nav-location), a form's submit() as a urlencoded POST (nav-form-post) and as a GET
// (nav-form-get, its query stripped from the name), `location.href` to another site
// (nav-cross-site), and a link followed by a trusted click (nav-click): the recorder
// presses the mouse over a link that covers the viewport through the DevTools protocol
// (--remote-debugging-pipe), as Puppeteer's page.click does — the only way to get user
// activation, which a script's a.click() does not have.
//
// Two protocols, one run each: `h2` (ALPN h2, what Chrome uses against any modern
// origin) and `h1` (ALPN http/1.1 over the same TLS, what it falls back to). Both are
// https at a public-looking name, not localhost: Sec-Fetch-* and the client hints go
// only to a potentially trustworthy origin, and localhost is one for a reason other
// than its scheme. The certificate is a throwaway self-signed one that Chrome is told
// to ignore (--ignore-certificate-errors), which changes nothing it sends after the
// handshake.
//
// Three names map to 127.0.0.1: a.larva.test (the page), b.larva.test (same site,
// another origin) and c.other.test (another site), so sec-fetch-site's three answers
// are each recorded. The cross-origin answers carry the CORS headers a credentialed
// request needs, so Chrome sends the actual request after any preflight.
//
// Values that name the machine — the port in :authority/host/origin/referer — are
// rewritten to `PORT`; the User-Agent and client-hint values are kept as headless
// Chrome sent them (HeadlessChrome brand), and the test compares those against the
// profile by shape, not text (see the test's comment).

import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { createSecureServer } from 'node:http2';
import { createServer as createHttpsServer } from 'node:https';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const [k, v] = a.replace(/^--/, '').split('=');
    return [k, v ?? true];
  }),
);
const CHROME = args.chrome ?? 'google-chrome';

// The page's script, run in Chrome: every request after the navigation and the
// script, one at a time so their order on the wire is the recording's order, then
// /done. Each path names the case it records.
const PAGE_JS = `
(async () => {
  const B = location.origin.replace('a.larva.test', 'b.larva.test');
  const C = location.origin.replace('a.larva.test', 'c.other.test');
  const steps = [
    () => fetch('/fetch-same-origin'),
    () => fetch(B + '/fetch-same-site'),
    () => fetch(C + '/fetch-cross-site'),
    () => fetch(C + '/fetch-no-cors', { mode: 'no-cors' }),
    () => fetch('/fetch-mode-same-origin', { mode: 'same-origin' }),
    () => fetch('/fetch-post', { method: 'POST', body: 'x=1', headers: { 'content-type': 'application/x-www-form-urlencoded' } }),
    () => fetch('/fetch-user-headers', { headers: { 'X-Custom': 'v', 'Accept': 'application/json' } }),
    () => fetch('/fetch-omit', { credentials: 'omit' }),
    () => new Promise((resolve) => {
      const x = new XMLHttpRequest();
      x.open('GET', '/xhr');
      x.onloadend = resolve;
      x.send();
    }),
  ];
  for (const s of steps) { try { await s(); } catch (e) {} }
  location.href = '/nav-location';
})();
`;
const PAGE = `<!doctype html><title>headers</title><script src="/script.js"></script><script>${PAGE_JS}</script>`;

// The navigation chain after PAGE, by path: each document starts the next navigation.
// A form's submit() fires no submit event and has no user activation, as location does.
const autoSubmit = (method, action) =>
  `<!doctype html><form method="${method}" action="${action}"><input name="q" value="a b"></form>` +
  '<script>document.forms[0].submit()</script>';
const NAV_PAGES = {
  '/nav-location': autoSubmit('post', '/nav-form-post'),
  '/nav-form-post': autoSubmit('get', '/nav-form-get'),
  '/nav-form-get':
    "<!doctype html><script>location.href = location.origin.replace('a.larva.test', 'c.other.test')" +
    " + '/nav-cross-site'</script>",
  '/nav-cross-site':
    "<!doctype html><script>location.href = location.origin.replace('c.other.test', 'a.larva.test')" +
    " + '/nav-click-page'</script>",
  // CLICK_PAGE is clicked by the recorder (clickAt) once it has been served.
  '/nav-click-page':
    '<!doctype html><style>a{position:fixed;inset:0;display:block}</style><a href="/nav-click">go</a>',
  '/nav-click': "<!doctype html><script>fetch('/done')</script>",
};

function makeCert(dir) {
  const key = join(dir, 'key.pem');
  const cert = join(dir, 'cert.pem');
  const r = spawnSync(
    'openssl',
    [
      'req',
      '-x509',
      '-newkey',
      'ec',
      '-pkeyopt',
      'ec_paramgen_curve:P-256',
      '-nodes',
      '-days',
      '1',
    ].concat(['-subj', '/CN=a.larva.test', '-keyout', key, '-out', cert]),
    { stdio: 'ignore' },
  );
  if (r.status !== 0) throw new Error('openssl req failed');
  return { key: readFileSync(key), cert: readFileSync(cert) };
}

// pairs turns node's flat rawHeaders into [name, value] pairs, the port masked.
function pairs(raw, port) {
  const out = [];
  for (let i = 0; i + 1 < raw.length; i += 2) {
    out.push([raw[i], String(raw[i + 1]).replaceAll(`:${port}`, ':PORT')]);
  }
  return out;
}

function respond(path, origin, send) {
  const cors = origin
    ? { 'access-control-allow-origin': origin, 'access-control-allow-credentials': 'true' }
    : {};
  if (NAV_PAGES[path] !== undefined) {
    send(200, { 'content-type': 'text/html' }, NAV_PAGES[path]);
  } else if (path === '/') {
    // A cookie for every later request, to record where Chrome puts it.
    send(200, { 'content-type': 'text/html', 'set-cookie': 'k=v; Path=/' }, PAGE);
  } else if (path === '/script.js') {
    send(200, { 'content-type': 'text/javascript' }, '');
  } else {
    send(200, { 'content-type': 'text/plain', ...cors }, 'ok');
  }
}

function run(protocol, dir) {
  const { key, cert } = makeCert(dir);
  const seen = {};
  return new Promise((resolve, reject) => {
    let child;
    let port;
    const record = (method, path, raw) => {
      const name = path === '/' ? 'navigation' : path.slice(1).replace(/\.js$/, '');
      if (name === 'nav-click-page') setTimeout(() => clickAt(child, 20, 20), 500);
      // A preflight is not the request; favicon is not the page's.
      if (method === 'OPTIONS' || name === 'favicon.ico') return;
      seen[name] = pairs(raw, port);
      if (name === 'done') {
        child.kill('SIGKILL');
        server.close();
        resolve(seen);
      }
    };
    let server;
    if (protocol === 'h2') {
      server = createSecureServer({ key, cert, allowHTTP1: false });
      server.on('stream', (stream, headers, _flags, raw) => {
        const path = headers[':path'].split('?')[0];
        record(headers[':method'], path, raw);
        const pre = headers[':method'] === 'OPTIONS';
        respond(pre ? '/preflight' : path, headers.origin, (status, h, body) => {
          const extra = pre
            ? {
                'access-control-allow-headers': headers['access-control-request-headers'] ?? '',
                'access-control-allow-methods': 'GET, POST',
              }
            : {};
          stream.respond({ ':status': status, ...h, ...extra });
          stream.end(body);
        });
      });
      server.on('sessionError', () => {});
    } else {
      server = createHttpsServer({ key, cert, ALPNProtocols: ['http/1.1'] }, (req, res) => {
        const path = req.url.split('?')[0];
        record(req.method, path, req.rawHeaders);
        const pre = req.method === 'OPTIONS';
        respond(pre ? '/preflight' : path, req.headers.origin, (status, h, body) => {
          if (pre) {
            h['access-control-allow-headers'] = req.headers['access-control-request-headers'] ?? '';
            h['access-control-allow-methods'] = 'GET, POST';
          }
          res.writeHead(status, h);
          res.end(body);
        });
      });
    }
    server.listen(0, '127.0.0.1', () => {
      port = server.address().port;
      child = spawn(
        CHROME,
        [
          '--headless=new',
          '--no-sandbox',
          '--disable-gpu',
          '--no-first-run',
          '--no-proxy-server',
          '--ignore-certificate-errors',
          '--user-data-dir=' + join(dir, `profile-${protocol}`),
          '--remote-debugging-pipe',
          '--host-resolver-rules=MAP a.larva.test 127.0.0.1, MAP b.larva.test 127.0.0.1, MAP c.other.test 127.0.0.1',
          `https://a.larva.test:${port}/`,
        ],
        { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] },
      );
      child.on('error', reject);
    });
    setTimeout(() => {
      server.close();
      child?.kill('SIGKILL');
      reject(new Error(`${protocol}: no /done within 60 s; saw ${Object.keys(seen).join(', ')}`));
    }, 60_000).unref();
  });
}

// clickAt presses and releases the left button at (x, y) of the page over the DevTools
// pipe (fd 3 in, fd 4 out, NUL-terminated JSON): a trusted click with user activation.
function clickAt(child, x, y) {
  const toChrome = child.stdio[3];
  const fromChrome = child.stdio[4];
  let id = 0;
  let buf = '';
  const waiting = new Map();
  const send = (method, params, sessionId) =>
    new Promise((resolve) => {
      id++;
      waiting.set(id, resolve);
      toChrome.write(JSON.stringify({ id, method, params, sessionId }) + '\0');
    });
  fromChrome.on('data', (chunk) => {
    buf += chunk;
    let at;
    while ((at = buf.indexOf('\0')) >= 0) {
      const msg = JSON.parse(buf.slice(0, at));
      buf = buf.slice(at + 1);
      waiting.get(msg.id)?.(msg.result);
    }
  });
  return (async () => {
    const { targetInfos } = await send('Target.getTargets', {});
    const page = targetInfos.find((t) => t.type === 'page');
    const { sessionId } = await send('Target.attachToTarget', {
      targetId: page.targetId,
      flatten: true,
    });
    for (const type of ['mousePressed', 'mouseReleased']) {
      await send(
        'Input.dispatchMouseEvent',
        { type, x, y, button: 'left', clickCount: 1 },
        sessionId,
      );
    }
  })();
}

// format writes one header pair per line, so a re-recording diffs by field.
export function format(out) {
  const lines = ['{'];
  lines.push(`  "chrome": ${JSON.stringify(out.chrome)},`);
  lines.push(`  "command": ${JSON.stringify(out.command)},`);
  lines.push(`  "protocol": ${JSON.stringify(out.protocol)},`);
  lines.push('  "requests": {');
  const names = Object.keys(out.requests);
  names.forEach((name, i) => {
    lines.push(`    ${JSON.stringify(name)}: [`);
    const fields = out.requests[name];
    fields.forEach((f, j) =>
      lines.push(`      ${JSON.stringify(f)}${j + 1 < fields.length ? ',' : ''}`),
    );
    lines.push(`    ]${i + 1 < names.length ? ',' : ''}`);
  });
  lines.push('  }', '}');
  return lines.join('\n') + '\n';
}

if (import.meta.main ?? process.argv[1] === fileURLToPath(import.meta.url)) {
  const version = spawnSync(CHROME, ['--version'], { encoding: 'utf8' }).stdout.trim();
  for (const protocol of ['h2', 'h1']) {
    const dir = mkdtempSync(join(tmpdir(), 'larva-headers-'));
    const requests = await run(protocol, dir);
    delete requests.done;
    const out = {
      chrome: version,
      command: 'node scripts/record-request-headers.mjs --record',
      protocol,
      requests,
    };
    const text = format(out);
    if (args.record) {
      const file = join(ROOT, `tests/headers/chrome-158-linux.${protocol}.json`);
      writeFileSync(file, text);
      console.log(`wrote ${file.slice(ROOT.length + 1)}`);
    } else {
      process.stdout.write(text);
    }
  }
}
