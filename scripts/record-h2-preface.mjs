#!/usr/bin/env node
// Local HTTP/2 preface recorder (#7), the sibling of record-tls-hello.mjs. A TLS
// listener on 127.0.0.1 that selects `h2` by ALPN, reads what the client writes after
// the handshake — the connection preface, its SETTINGS, WINDOW_UPDATE and the first
// request's HEADERS — and closes without answering, so nothing of the capture depends on
// an HTTP/2 stack of ours. It prints the Akamai-style H2 fingerprint and, with --record,
// writes Chrome's raw bytes to tests/h2/, which pkg/http/h2_fingerprint_test.odin
// compares Larva's own preface against.
//
//   node scripts/record-h2-preface.mjs [--record] [--chrome=google-chrome] [--odin=odin]
//
// The certificate is a throwaway self-signed one made with the openssl CLI; Chrome is
// told to ignore it (--ignore-certificate-errors), which changes nothing it sends after
// the handshake. Node's TLS is OpenSSL, which does not negotiate ALPS, so Chrome sends
// its SETTINGS in the clear frame as it does to any server without ALPS.
//
// Chrome's ALPS value (the settings it sends inside the handshake when a server does
// negotiate ALPS for h2) needs a BoringSSL server: scripts/record-alps, an Odin program
// over pkg/tls's archives, run here with `odin run` after the preface is captured. With
// --record it goes to tests/h2/chrome-158-linux.alps.hex, which pkg/profile's
// alps_settings must equal (pkg/tls/fingerprint_test.odin).

import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createServer } from 'node:tls';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const args = Object.fromEntries(
  process.argv.slice(2).map((a) => {
    const [k, v] = a.replace(/^--/, '').split('=');
    return [k, v ?? true];
  }),
);
const CHROME = args.chrome ?? 'google-chrome';
const OUT = join(ROOT, 'tests/h2/chrome-158-linux.preface.hex');
const OUT_ALPS = join(ROOT, 'tests/h2/chrome-158-linux.alps.hex');
const ODIN = args.odin ?? 'odin';
const MAGIC = Buffer.from('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n', 'latin1');
const TYPE_HEADERS = 1;
const FLAG_END_HEADERS = 0x4;

// frames splits the bytes after the client magic into {type, flags, stream, payload};
// `done` is true once a HEADERS frame carrying END_HEADERS is complete.
export function frames(buf) {
  const out = [];
  let p = buf.subarray(0, MAGIC.length).equals(MAGIC) ? MAGIC.length : 0;
  let done = false;
  while (p + 9 <= buf.length) {
    const len = buf.readUIntBE(p, 3);
    if (p + 9 + len > buf.length) break;
    const f = {
      type: buf[p + 3],
      flags: buf[p + 4],
      stream: buf.readUInt32BE(p + 5) & 0x7fffffff,
      payload: buf.subarray(p + 9, p + 9 + len),
    };
    out.push(f);
    p += 9 + len;
    if (f.type === TYPE_HEADERS && f.flags & FLAG_END_HEADERS) {
      done = true;
      break;
    }
  }
  return { frames: out, done, length: p };
}

// akamai is the fingerprint Akamai's paper defines: SETTINGS id:value pairs in order |
// the WINDOW_UPDATE increment | PRIORITY frames | pseudo-header order. The last needs
// HPACK; Chrome's HEADERS block starts with indexed or literal-with-indexing fields of
// the static table, so the order is read off the first four representations' indices.
export function akamai(fs) {
  const settings = [];
  let window = '00';
  const prio = [];
  for (const f of fs) {
    if (f.type === 4 && !(f.flags & 1)) {
      for (let i = 0; i + 6 <= f.payload.length; i += 6) {
        settings.push(`${f.payload.readUInt16BE(i)}:${f.payload.readUInt32BE(i + 2)}`);
      }
    }
    if (f.type === 8 && f.stream === 0) window = String(f.payload.readUInt32BE(0) & 0x7fffffff);
    if (f.type === 2) prio.push(f.stream);
  }
  return `${settings.join(';')}|${window}|${prio.length ? prio.join(',') : '0'}`;
}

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
    ].concat(['-subj', '/CN=echo.larva.test', '-keyout', key, '-out', cert]),
    { stdio: 'ignore' },
  );
  if (r.status !== 0) throw new Error('openssl req failed');
  return { key: readFileSync(key), cert: readFileSync(cert) };
}

function chromeAt(port, dir) {
  return spawn(
    CHROME,
    [
      '--headless=new',
      '--no-sandbox',
      '--disable-gpu',
      '--no-first-run',
      '--no-proxy-server',
      '--ignore-certificate-errors',
      '--user-data-dir=' + join(dir, `profile-${port}`),
      // The name record-tls-hello.mjs uses, for the same reason: a public-looking
      // host, not `localhost`, which Chrome treats specially.
      `--host-resolver-rules=MAP echo.larva.test 127.0.0.1`,
      `https://echo.larva.test:${port}/`,
    ],
    { stdio: 'ignore' },
  );
}

// captureAlps runs scripts/record-alps and points Chrome at it; resolves with the hex
// ALPS value Chrome sent, `-` for an empty one, or `none` when it negotiated none.
function captureAlps(dir) {
  return new Promise((resolve, reject) => {
    const server = spawn(
      ODIN,
      [
        'run',
        join(ROOT, 'scripts/record-alps'),
        `-collection:lava=${ROOT}`,
        `-out:${join(dir, 'record-alps')}`,
        '--',
        join(dir, 'cert.pem'),
        join(dir, 'key.pem'),
      ],
      { stdio: ['ignore', 'pipe', 'inherit'] },
    );
    let chrome;
    let out = '';
    server.stdout.on('data', (d) => {
      out += d;
      const port = /^port (\d+)$/m.exec(out);
      if (port && !chrome) chrome = chromeAt(Number(port[1]), dir);
      const alps = /^alps (\S+)$/m.exec(out);
      if (alps) {
        chrome?.kill('SIGKILL');
        resolve(alps[1]);
      }
    });
    server.on('error', reject);
    setTimeout(() => {
      server.kill('SIGKILL');
      chrome?.kill('SIGKILL');
      reject(new Error('no ALPS handshake within 120 s'));
    }, 120_000).unref();
  });
}

function capture(run, dir) {
  const { key, cert } = makeCert(dir);
  return new Promise((resolve, reject) => {
    let child;
    const server = createServer({ key, cert, ALPNProtocols: ['h2'] }, (sock) => {
      let buf = Buffer.alloc(0);
      sock.on('data', (d) => {
        buf = Buffer.concat([buf, d]);
        const r = frames(buf);
        if (r.done) {
          sock.destroy();
          server.close();
          child.kill('SIGKILL');
          resolve(buf.subarray(0, r.length));
        }
      });
      sock.on('error', () => {});
    });
    server.listen(0, '127.0.0.1', () => {
      child = run(server.address().port, dir);
      child.on('error', reject);
    });
    setTimeout(() => {
      server.close();
      child?.kill('SIGKILL');
      reject(new Error('no HTTP/2 HEADERS within 30 s'));
    }, 30_000).unref();
  });
}

if (import.meta.main ?? process.argv[1] === fileURLToPath(import.meta.url)) {
  const dir = mkdtempSync(join(tmpdir(), 'larva-h2-'));
  const raw = await capture(chromeAt, dir);
  const { frames: fs } = frames(raw);
  console.log(`chrome: ${akamai(fs)}`);
  for (const f of fs) {
    console.log(
      `  type=${f.type} flags=0x${f.flags.toString(16)} stream=${f.stream} ${f.payload.length}B`,
    );
  }
  const alps = await captureAlps(dir);
  console.log(`chrome ALPS (h2): ${alps}`);
  if (args.record) {
    writeFileSync(OUT, raw.toString('hex') + '\n');
    console.log(`wrote ${OUT.slice(ROOT.length + 1)}`);
    // record-alps prints an empty value as `-`; the file holds the hex, empty for none.
    writeFileSync(OUT_ALPS, (alps === '-' ? '' : alps) + '\n');
    console.log(`wrote ${OUT_ALPS.slice(ROOT.length + 1)}`);
  }
}
