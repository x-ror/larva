// Shared by the oracle runners' tests (run-web-oracle.test.mjs, run-dom-oracle.test.mjs):
// run a command with its stdout read through a pipe by a reader that STALLS.
//
// Why: the mutation gate reads a runner's report through a pipe, and a runner that ends
// in process.exit() drops whatever is still queued on it. Read through spawnSync, a test
// of that was a coin toss (#177): spawnSync's reader on another core can drain the pipe
// as fast as the report is written, so nothing is ever queued and process.exit() loses
// nothing. Measured with each runner's exit reverted to process.exit(): web 6 of 12 and
// DOM 5 of 12 runs failed (16 cores), so the mutation gate recorded the web entry
// SURVIVED.
//
// The reader takes the first chunk, then reads nothing for `stallMs`, then drains the
// rest. Both runners print nothing until every case has run, so the stall starts when
// the report does; the pipe (64 KiB) and the stream's buffer fill within it, and the
// rest of a few-hundred-KiB report is left queued in the runner. A runner that exits
// with output queued loses it there; one that waits for the pipe does not.

import { spawn } from 'node:child_process';

/**
 * @param {string[]} argv  node arguments (the runner script first).
 * @param {{cwd: string, env: object, stallMs: number}} opts
 * @returns {Promise<{status: number|null, stdout: string, stderr: string}>}
 */
export function runStalled(argv, { cwd, env, stallMs }) {
  return new Promise((resolveRun, reject) => {
    const child = spawn(process.execPath, argv, { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (d) => (stderr += d));
    child.stdout.once('data', (d) => {
      stdout += d;
      child.stdout.pause();
      setTimeout(() => {
        child.stdout.on('data', (more) => (stdout += more));
        child.stdout.resume();
      }, stallMs);
    });
    const timer = setTimeout(() => child.kill('SIGKILL'), 60_000);
    child.on('error', reject);
    child.on('close', (status) => {
      clearTimeout(timer);
      resolveRun({ status, stdout, stderr });
    });
  });
}
