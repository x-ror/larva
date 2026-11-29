// Tests for scripts/lib/smoke.mjs, the process smokes' shared plumbing. In-process: each
// helper is driven with a stand-in command or a node client, never bin/lava — what
// lava does over these is the smokes' own business (make test-*-smoke).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { connect } from 'node:http2';
import { get as httpsGet } from 'node:https';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { H2_TESTDATA, h2Origin, listen, run, trustTestCA } from './smoke.mjs';

test('run collects the exit status and both streams as bytes', async () => {
  const r = await run('/bin/sh', ['-c', 'printf out; printf err >&2; exit 3'], {
    timeoutMs: 10_000,
  });
  assert.equal(r.status, 3, 'run lost the exit status');
  assert.equal(r.timedOut, false);
  assert.ok(Buffer.isBuffer(r.stdout));
  assert.equal(r.stdout.toString(), 'out', 'run lost stdout');
  assert.equal(r.stderr.toString(), 'err', 'run lost stderr');
});

test('run kills a command that outlives its timeout and says so', async () => {
  const t0 = Date.now();
  const r = await run('/bin/sh', ['-c', 'printf started; exec sleep 5'], { timeoutMs: 200 });
  const took = Date.now() - t0;
  assert.equal(r.timedOut, true, 'a killed command was not reported as timed out');
  assert.ok(took < 4_000, `run waited ${took}ms for a command it should have killed at 200 ms`);
  assert.equal(r.stdout.toString(), 'started', 'output before the kill was dropped');
});

test('run passes the environment it is given', async () => {
  const r = await run('/bin/sh', ['-c', 'printf %s "$SMOKE_PROBE"'], {
    env: { ...process.env, SMOKE_PROBE: 'seen' },
    timeoutMs: 10_000,
  });
  assert.equal(r.stdout.toString(), 'seen');
});

test('listen binds loopback on a free port and resolves with it', async () => {
  const server = createServer((_req, res) => res.end('ok'));
  const port = await listen(server);
  try {
    assert.ok(Number.isInteger(port) && port > 0, `listen resolved ${port}`);
    assert.equal(server.address().port, port);
    assert.equal(server.address().address, '127.0.0.1', 'listen bound beyond loopback');
  } finally {
    server.close();
  }
});

test('trustTestCA points SSL_CERT_FILE at the h2 test CA and keeps the rest', () => {
  const env = trustTestCA({ KEEP: '1', SSL_CERT_FILE: '/elsewhere' });
  assert.equal(env.KEEP, '1');
  assert.equal(env.SSL_CERT_FILE, join(H2_TESTDATA, 'ca.pem'), 'SSL_CERT_FILE is not the test CA');
  assert.ok(existsSync(env.SSL_CERT_FILE), `${env.SSL_CERT_FILE} does not exist`);
});

test('h2Origin speaks HTTP/2 over TLS with the test certificate, and only HTTP/2', async () => {
  const origin = h2Origin((req, res) => res.end(`v${req.httpVersion}`));
  const port = await listen(origin);
  const ca = readFileSync(join(H2_TESTDATA, 'ca.pem'));
  try {
    const body = await new Promise((resolve, reject) => {
      const session = connect(`https://127.0.0.1:${port}`, { ca });
      session.on('error', reject);
      const req = session.request({ ':path': '/' });
      let text = '';
      req.setEncoding('utf8');
      req.on('data', (d) => (text += d));
      req.on('end', () => {
        session.close();
        resolve(text);
      });
      req.on('error', reject);
    });
    assert.equal(body, 'v2.0');
    // A client that offers only HTTP/1.1 by ALPN never reaches the handler (node answers
    // it 403 itself): that is what lets the smokes count a pass as an h2 pass.
    const h1 = await new Promise((resolve) => {
      httpsGet(`https://127.0.0.1:${port}/`, { ca }, (res) => {
        let text = '';
        res.setEncoding('utf8');
        res.on('data', (d) => (text += d));
        res.on('end', () => resolve(`${res.statusCode} ${text}`));
      }).on('error', (e) => resolve(`refused: ${e.code ?? e.message}`));
    });
    assert.doesNotMatch(h1, /v1\.1/, `an HTTP/1.1 client reached the handler: ${h1}`);
  } finally {
    origin.close();
  }
});
