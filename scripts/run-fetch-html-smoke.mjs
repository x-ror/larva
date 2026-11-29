#!/usr/bin/env node
// `make test-fetch-html-smoke`: `lava fetch` end to end (DOM stage 3c) — a redirect,
// a content coding and the charset of the page it lands on — against a local origin,
// with Chrome's recording as the expectation.
//
// Each check serves the bytes of a tests/dom navigation case (navCharset) behind a
// 302 that sets a cookie the page then requires (pkg/http/cookie: a hop sends what the
// one before it set), compressed, with the case's own Content-Type, and requires `lava fetch`'s stdout
// to equal the case's recorded `#serialize` view byte for byte: the same page Chrome
// decoded and serialized when the case was recorded, reached over HTTP instead of from
// a file. The redirect and the coding are pkg/http's; the charset is pkg/html's
// decode_document with Content-Type's label (cmd/lava/main.odin fetch_command).
//
// Every check runs twice: over HTTP/1.1 in the clear, and over HTTP/2 (#7) from an
// h2-only TLS origin (node:http2, allowHTTP1 off), which a client that did not offer
// h2 by ALPN could not reach at all. lava trusts that origin's certificate through
// SSL_CERT_FILE, pointed at pkg/http's test CA; the HTTP/2 side counts the streams it
// served, so a pass cannot come from any other protocol.
//
// Not in `make test`: it binds 127.0.0.1 ports, as test-fetch-smoke does. Needs
// bin/lava and node (zlib for gzip, brotli and zstd), not Chrome.

import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createSecureServer } from 'node:http2';
import { join } from 'node:path';
import { brotliCompressSync, gzipSync, zstdCompressSync } from 'node:zlib';
import { CASES_DIR, navCharset, navContentType, splitViews } from './lib/dom-oracle.mjs';
import { ROOT, parseExpected } from './lib/web-oracle.mjs';

const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin/lava');
const H2_TESTDATA = join(ROOT, 'pkg/http/testdata/h2');

// Each case is one of the encodings' paths through decode_document: a <meta> prescan
// (http-equiv), Content-Type's label over a contrary <meta>, a BOM, Shift_JIS, and the
// windows-1252 default. Codings rotate over them; to 127.0.0.1 Lava offers all four
// (pkg/http accept_encoding).
const CHECKS = [
  ['site-legacy-latin1.nav', 'gzip'],
  ['charset-transport.nav-windows-1252', 'br'],
  ['site-forum-thread.nav', 'zstd'],
  ['site-jp-portal.nav', 'gzip'],
  ['charset-default.nav', 'identity'],
];

const ENCODERS = {
  gzip: gzipSync,
  br: brotliCompressSync,
  zstd: zstdCompressSync,
  identity: (b) => b,
};

// handle serves both origins: node:http2's compatibility API takes the same calls, with
// headers as an object (a repeated field as an array).
function handle(req, res) {
  const m = /^\/(go|page)\/([\w.-]+)\/(\w+)$/.exec(req.url);
  if (!m) {
    res.writeHead(404, { 'Content-Length': '0' });
    return res.end();
  }
  const [, kind, name, coding] = m;
  if (kind === 'go') {
    // The cookie jar across the redirect: the page answers only a request whose Cookie
    // is exactly the one set here for /page (the second cookie's path keeps it off the
    // next hop).
    res.writeHead(302, {
      Location: `/page/${name}/${coding}`,
      'Content-Length': '0',
      'Set-Cookie': [`larva_go=${name}; Path=/page; HttpOnly`, `larva_hop=1; Path=/go`],
    });
    return res.end();
  }
  if (req.headers.cookie !== `larva_go=${name}`) {
    res.writeHead(403, { 'Content-Length': '0' });
    return res.end();
  }
  const body = ENCODERS[coding](readFileSync(join(CASES_DIR, `${name}.html`)));
  const headers = {
    'Content-Type': navContentType(navCharset(name)),
    'Content-Length': String(body.length),
  };
  if (coding !== 'identity') headers['Content-Encoding'] = coding;
  res.writeHead(200, headers);
  res.end(body);
}

const server = createServer(handle);
await new Promise((r) => server.listen(0, '127.0.0.1', r));
let h2Streams = 0;
const h2server = createSecureServer(
  {
    key: readFileSync(join(H2_TESTDATA, 'server.key')),
    cert: readFileSync(join(H2_TESTDATA, 'server.pem')),
    allowHTTP1: false,
  },
  (req, res) => {
    if (req.httpVersion === '2.0') h2Streams++;
    handle(req, res);
  },
);
await new Promise((r) => h2server.listen(0, '127.0.0.1', r));
const ORIGINS = [
  ['http/1.1', `http://127.0.0.1:${server.address().port}`],
  ['h2', `https://127.0.0.1:${h2server.address().port}`],
];

const jobs = [];
for (const [proto, origin] of ORIGINS) {
  for (const [name, coding] of CHECKS) {
    jobs.push({
      proto,
      name,
      coding,
      want: splitViews(
        parseExpected(readFileSync(join(CASES_DIR, `${name}.expected`), 'utf8')).output,
      ).serialize,
      url: `${origin}/go/${name}/${coding}`,
    });
  }
}

const results = await Promise.all(
  jobs.map(async (job) => ({ job, run: await runLava(['fetch', job.url]) })),
);

let failed = 0;
for (const { job, run } of results) {
  const { proto, name, coding, want } = job;
  const got = run.stdout.toString('utf8');
  const stderr = run.stderr.toString('utf8');
  if (!run.timedOut && run.status === 0 && got === want && /\(1 redirects\)/.test(stderr)) {
    console.log(
      `PASS ${proto} ${name} (${coding}; ${/^charset: .*$/m.exec(stderr)?.[0] ?? 'no charset line'})`,
    );
  } else {
    failed++;
    const why = run.timedOut ? 'timed out after 15s' : `exit ${run.status}`;
    console.log(`FAIL ${proto} ${name} (${coding}): ${why}\n${stderr}`);
    if (!run.timedOut) {
      const at = [...want].findIndex((ch, i) => ch !== got[i]);
      console.log(`  first difference at ${at}: want ${JSON.stringify(want.slice(at, at + 40))}`);
      console.log(`                         got  ${JSON.stringify(got.slice(at, at + 40))}`);
    }
  }
}
server.close();
h2server.close();
// Two streams per check (the redirect and the page), each on its own connection.
if (h2Streams !== 2 * CHECKS.length) {
  failed++;
  console.log(`FAIL h2: served ${h2Streams} HTTP/2 streams, want ${2 * CHECKS.length}`);
}
const total = ORIGINS.length * CHECKS.length;
console.log(`fetch html smoke: ${total - failed} pass, ${failed} fail`);
process.exit(failed ? 1 : 0);

function runLava(args) {
  return new Promise((resolve) => {
    const env = { ...process.env, SSL_CERT_FILE: join(H2_TESTDATA, 'ca.pem') };
    const child = spawn(LAVA, args, { stdio: ['ignore', 'pipe', 'pipe'], env });
    const out = [];
    const err = [];
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, 15_000);
    child.stdout.on('data', (d) => out.push(d));
    child.stderr.on('data', (d) => err.push(d));
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({ status, timedOut, stdout: Buffer.concat(out), stderr: Buffer.concat(err) });
    });
  });
}
