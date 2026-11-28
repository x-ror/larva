#!/usr/bin/env node
// `make test-page-fetch-h2-smoke`: a page's own fetch() and XMLHttpRequest go over HTTP/2,
// with Chrome 158's header fields (#8). A page `lava page --origin=` runs at an
// h2-only TLS origin (node:http2, allowHTTP1 off) — which a client that did not offer h2
// by ALPN could not reach at all — makes the same-origin requests
// scripts/record-request-headers.mjs recorded from Chrome, and the server compares every
// stream's fields, in order, with tests/headers/chrome-158-linux.h2.json. The page's
// cookie is set through document.cookie, so the Cookie field rides fetch.js's jar as
// it would after the recorded navigation's Set-Cookie.
//
// lava trusts the origin's certificate through SSL_CERT_FILE, pointed at pkg/http's
// test CA (valid for 127.0.0.1 only, so the recording's a.larva.test is read as
// 127.0.0.1). User-Agent and Sec-CH-UA were recorded from headless Chrome and are
// compared with the profile's, as pkg/http/request_headers_test.odin does.
//
// Not in `make test`: it binds a 127.0.0.1 port. Needs bin/lava and node, not Chrome.

import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createSecureServer } from 'node:http2';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { ROOT } from './lib/web-oracle.mjs';

const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin/lava');
const H2_TESTDATA = join(ROOT, 'pkg/http/testdata/h2');
const RECORDING = JSON.parse(
  readFileSync(join(ROOT, 'tests/headers/chrome-158-linux.h2.json'), 'utf8'),
);
// The profile's User-Agent and brands (pkg/profile CHROME_158_LINUX).
const USER_AGENT =
  'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36';
const SEC_CH_UA = '"Chromium";v="158", "Not.A/Brand";v="24", "Google Chrome";v="158"';

// The recorded same-origin requests, made the way the recorder's page makes them.
const PAGE = `<!doctype html><script>
document.cookie = 'k=v; Path=/';
const steps = [
  ['fetch-same-origin', () => fetch('/fetch-same-origin')],
  ['fetch-mode-same-origin', () => fetch('/fetch-mode-same-origin', { mode: 'same-origin' })],
  ['fetch-post', () => fetch('/fetch-post', { method: 'POST', body: 'x=1', headers: { 'content-type': 'application/x-www-form-urlencoded' } })],
  ['fetch-user-headers', () => fetch('/fetch-user-headers', { headers: { 'X-Custom': 'v', 'Accept': 'application/json' } })],
  ['fetch-omit', () => fetch('/fetch-omit', { credentials: 'omit' })],
  ['xhr', () => new Promise((resolve, reject) => {
    const x = new XMLHttpRequest();
    x.open('GET', '/xhr');
    x.onload = () => resolve({ text: () => x.responseText });
    x.onerror = () => reject(new Error('xhr error'));
    x.send();
  })],
];
(async () => {
  for (const [name, step] of steps) {
    try {
      const r = await step();
      console.log(name + ' ' + (await r.text()));
    } catch (e) {
      console.log(name + ' FAILED ' + e);
    }
  }
})();
</script>`;

// expected is the recording's fields for `name` as Larva at 127.0.0.1:PORT must send them.
function expected(name) {
  return RECORDING.requests[name].map(([n, v]) => {
    let value = v.replaceAll('a.larva.test:PORT', '127.0.0.1:PORT');
    if (n === 'user-agent') value = USER_AGENT;
    if (n === 'sec-ch-ua') value = SEC_CH_UA;
    return [n, value];
  });
}

function differences(name, got) {
  const want = expected(name);
  const out = [];
  for (let i = 0; i < Math.max(want.length, got.length); i++) {
    const w = want[i] ? want[i].join(': ') : '<none>';
    const g = got[i] ? got[i].join(': ') : '<none>';
    if (w !== g) out.push(`  field ${i}: want ${w}\n            got  ${g}`);
  }
  return out;
}

const seen = {};
const server = createSecureServer({
  key: readFileSync(join(H2_TESTDATA, 'server.key')),
  cert: readFileSync(join(H2_TESTDATA, 'server.pem')),
  allowHTTP1: false,
});
server.on('stream', (stream, headers, _flags, raw) => {
  const port = server.address().port;
  const fields = [];
  for (let i = 0; i + 1 < raw.length; i += 2) {
    fields.push([raw[i], String(raw[i + 1]).replaceAll(`:${port}`, ':PORT')]);
  }
  seen[headers[':path'].slice(1)] = fields;
  stream.respond({ ':status': 200, 'content-type': 'text/plain' });
  stream.end('h2');
});
server.on('sessionError', () => {});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const port = server.address().port;
const dir = mkdtempSync(join(tmpdir(), 'larva-page-h2-'));
let run;
try {
  const page = join(dir, 'page.html');
  writeFileSync(page, PAGE);
  // Asynchronous, so the server above keeps answering while lava runs.
  run = await new Promise((resolve) => {
    const child = spawn(LAVA, ['page', `--origin=https://127.0.0.1:${port}/`, page], {
      env: { ...process.env, SSL_CERT_FILE: join(H2_TESTDATA, 'ca.pem') },
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => (stdout += d));
    child.stderr.on('data', (d) => (stderr += d));
    const timer = setTimeout(() => child.kill('SIGKILL'), 30_000);
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({ status, stdout, stderr });
    });
  });
} finally {
  server.close();
  rmSync(dir, { recursive: true, force: true });
}

let failed = 0;
const names = [
  'fetch-same-origin',
  'fetch-mode-same-origin',
  'fetch-post',
  'fetch-user-headers',
  'fetch-omit',
  'xhr',
];
for (const name of names) {
  const said = run.stdout.includes(`${name} h2\n`);
  const got = seen[name];
  const diff = got ? differences(name, got) : ['no h2 stream reached the server'];
  if (said && diff.length === 0) {
    console.log(`ok   ${name}`);
  } else {
    failed++;
    // The first difference on the FAIL line itself, so a one-line summary of the
    // run (scripts/run-mutations.mjs keeps FAIL lines) still says why.
    const why = diff.length
      ? diff[0].trim().split('\n')[0]
      : 'the page did not read the h2 response';
    console.log(`FAIL ${name}: ${why}`);
    for (const line of diff.slice(1)) console.log(line);
  }
}
if (failed) {
  console.log(`lava exited ${run.status}\nstdout:\n${run.stdout}\nstderr:\n${run.stderr}`);
  console.log(`page fetch h2 smoke: ${failed} of ${names.length} failed`);
  process.exit(1);
}
console.log(`page fetch h2 smoke: ${names.length} requests over h2 with Chrome 158's fields`);
