// What the process smokes (scripts/run-*-smoke.mjs) share: the lava binary under test,
// a loopback listener, pkg/http's h2 test origin and the CA lava trusts it through, and
// running a command to completion under a kill timeout. Each smoke keeps its own checks
// and its own report lines — those are what the mutation manifest's make: entries read.
//
// Tested in-process by scripts/lib/smoke.test.mjs; what lava does over these is the
// smokes' own business.

import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createSecureServer } from 'node:http2';
import { join } from 'node:path';
import { ROOT } from './web-oracle.mjs';

/** The binary under test: LAVA_BIN (the Makefile passes it), else bin/lava. */
export const LAVA = process.env.LAVA_BIN || join(ROOT, 'bin/lava');

/** pkg/http's HTTP/2 test material: ca.pem, and a server.pem valid for 127.0.0.1. */
export const H2_TESTDATA = join(ROOT, 'pkg/http/testdata/h2');

/**
 * `env` with SSL_CERT_FILE pointed at the test CA, so lava trusts h2Origin.
 * @param {NodeJS.ProcessEnv} [env]
 */
export function trustTestCA(env = process.env) {
  return { ...env, SSL_CERT_FILE: join(H2_TESTDATA, 'ca.pem') };
}

/**
 * An HTTP/2-only TLS origin over the test certificate. allowHTTP1 is off, so a client
 * that did not offer h2 by ALPN cannot reach it at all, and a pass is an h2 pass.
 * @param {(req: any, res: any) => void} [onRequest] the compatibility-API handler
 */
export function h2Origin(onRequest) {
  return createSecureServer(
    {
      key: readFileSync(join(H2_TESTDATA, 'server.key')),
      cert: readFileSync(join(H2_TESTDATA, 'server.pem')),
      allowHTTP1: false,
    },
    onRequest,
  );
}

/**
 * Binds `server` to 127.0.0.1 on a port the kernel picks.
 * @returns {Promise<number>} the port
 */
export function listen(server) {
  return new Promise((resolve) =>
    server.listen(0, '127.0.0.1', () => resolve(server.address().port)),
  );
}

/**
 * Runs `bin args` to completion, asynchronously so the caller's servers keep answering
 * while it runs, and SIGKILLs it after `timeoutMs`.
 * @param {string} bin
 * @param {string[]} args
 * @param {{env?: NodeJS.ProcessEnv, timeoutMs: number}} opts
 * @returns {Promise<{status: number|null, timedOut: boolean, stdout: Buffer, stderr: Buffer}>}
 */
export function run(bin, args, { env = process.env, timeoutMs }) {
  return new Promise((resolve) => {
    const child = spawn(bin, args, { stdio: ['ignore', 'pipe', 'pipe'], env });
    const out = [];
    const err = [];
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, timeoutMs);
    child.stdout.on('data', (d) => out.push(d));
    child.stderr.on('data', (d) => err.push(d));
    child.on('close', (status) => {
      clearTimeout(timer);
      resolve({ status, timedOut, stdout: Buffer.concat(out), stderr: Buffer.concat(err) });
    });
  });
}
