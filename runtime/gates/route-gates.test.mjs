import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { routePaths, ALWAYS, TIERS } from './route-gates.mjs';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

test('ALWAYS is included for any path', () => {
  const r = routePaths(['README.md']);
  for (const t of ALWAYS) assert.ok(r.targets.includes(t), t);
});

test('loader.js routes web oracle and js checks', () => {
  const r = routePaths(['pkg/runtime/js/bootstrap/loader.js']);
  assert.ok(r.targets.includes('make test-web'));
  assert.ok(r.targets.includes('make check-js'));
  assert.ok(r.targets.includes('make check-primordials'));
});

test('buffer path routes odin-green, web oracle, and bench-gate (non-CI)', () => {
  const r = routePaths(['pkg/runtime/buffer.odin']);
  assert.ok(r.targets.includes('make test-odin-green'));
  assert.ok(r.targets.includes('make test-web'));
  assert.ok(r.targets.includes('make bench-gate'));
  assert.ok(r.nonCi.includes('make bench-gate'));
});

test('bench path routes bench-gate, reported as non-CI', () => {
  const r = routePaths(['bench/micro/url.js']);
  assert.ok(r.targets.includes('make bench-gate'));
  assert.ok(r.nonCi.includes('make bench-gate'));
});

test('the always-set runs the green cmd/lava gate and web oracle', () => {
  const t = routePaths(['pkg/runtime/page.odin']).targets;
  for (const g of ['make test-odin-green', 'make test-odin-green SERIAL=1', 'make test-web'])
    assert.ok(t.includes(g), g);
  for (const g of ['make test', 'make test-odin-serial']) assert.ok(!t.includes(g), g);
});

test('fetch internals and xhr route test-web, test-odin-green, and test-page-fetch-h2-smoke', () => {
  for (const p of [
    'pkg/runtime/fetch.odin',
    'pkg/runtime/js/internal/fetch.js',
    'pkg/runtime/js/internal/fetch/headers.js',
    'pkg/runtime/js/internal/fetch/body.js',
  ]) {
    const t = routePaths([p]).targets;
    for (const g of [
      'make test-web',
      'make test-odin-green',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
    ])
      assert.ok(t.includes(g), p + ' ' + g);
  }
  const xt = routePaths(['pkg/runtime/js/internal/xhr.js']).targets;
  for (const g of ['make test-web', 'make test-odin-green', 'make test-page-fetch-h2-smoke'])
    assert.ok(xt.includes(g), 'xhr.js ' + g);
  assert.ok(
    routePaths(['scripts/run-page-fetch-h2-smoke.mjs']).targets.includes(
      'make test-page-fetch-h2-smoke',
    ),
  );
});

test('crypto internals route test-odin-green and test-web', () => {
  for (const p of ['pkg/runtime/crypto.odin', 'pkg/runtime/js/internal/crypto/random.js']) {
    const t = routePaths([p]).targets;
    for (const g of ['make test-odin-green', 'make test-web']) assert.ok(t.includes(g), p + ' ' + g);
  }
});

test('hot internal JS modules route bench-gate', () => {
  for (const p of [
    'pkg/runtime/js/internal/url.js',
    'pkg/runtime/js/internal/idna.js',
    'pkg/runtime/js/internal/punycode.js',
    'pkg/runtime/js/internal/encoding.js',
    'pkg/runtime/js/internal/blob.js',
  ]) {
    assert.ok(routePaths([p]).targets.includes('make bench-gate'), p);
  }
});

test('invalid **.js style is not required — **/* works', () => {
  const r = routePaths(['pkg/runtime/js/bootstrap/console.js']);
  assert.ok(r.targets.includes('make check-js'));
});

test('TLS, picohttpparser, and profile route http tests, smokes, and serve/web', () => {
  for (const p of ['pkg/runtime/picohttpparser/picohttpparser.odin', 'pkg/tls/tls.odin']) {
    const t = routePaths([p]).targets;
    for (const g of ['make test-http-odin', 'make test-fetch-html-smoke', 'make test-serve'])
      assert.ok(t.includes(g), p + ' ' + g);
  }
  assert.ok(routePaths(['pkg/tls/tls.odin']).targets.includes('make test-page-fetch-h2-smoke'));
  const pt = routePaths(['pkg/profile/profile.odin']).targets;
  for (const g of [
    'make test-http-odin',
    'make test-fetch-html-smoke',
    'make test-page-fetch-h2-smoke',
    'make test-web',
  ])
    assert.ok(pt.includes(g), g);
});

test('pkg/http routes its own Odin tests and fetch smokes', () => {
  for (const p of [
    'pkg/http/content_coding.odin',
    'pkg/http/transfer_linux.odin',
    'pkg/http/testdata/content-coding/gen.mjs',
  ]) {
    const t = routePaths([p]).targets;
    assert.ok(t.includes('make test-http-odin'), p);
    assert.ok(t.includes('make test-fetch-html-smoke'), p);
    assert.ok(t.includes('make test-page-fetch-h2-smoke'), p);
  }
});

test('pkg/adapters and page_crawl route test-serve and test-bench-pages-smoke', () => {
  for (const p of [
    'pkg/adapters/serve.odin',
    'pkg/runtime/page_crawl.odin',
    'pkg/adapters/serve_test.odin',
    'scripts/run-serve-smoke.mjs',
  ]) {
    const t = routePaths([p]).targets;
    assert.ok(t.includes('make test-serve'), p);
    assert.ok(t.includes('make test-odin-green'), p);
  }
  for (const p of ['pkg/runtime/page_crawl.odin', 'pkg/runtime/page.odin', 'bench/pages/main.odin']) {
    const pt = routePaths([p]).targets;
    assert.ok(pt.includes('make test-bench-pages-smoke'), p);
    assert.ok(pt.includes('make test-dom'), p);
  }
});

test('every make target referenced by TIERS, ALWAYS, and ROUTES exists in Makefile', () => {
  const makefile = readFileSync(join(ROOT, 'Makefile'), 'utf8');
  const makeTargets = new Set(
    [...makefile.matchAll(/^([a-zA-Z0-9_-]+):/gm)].map((m) => m[1]),
  );

  const probePaths = [
    'Makefile',
    '.github/workflows/ci.yml',
    '.github/actions/setup-env/action.yml',
    'pkg/runtime/buffer.odin',
    'pkg/runtime/typed_array.odin',
    'pkg/jsc/bindings.odin',
    'pkg/runtime/picohttpparser/picohttpparser.odin',
    'pkg/tls/tls.odin',
    'pkg/runtime/fetch.odin',
    'pkg/runtime/js/internal/fetch.js',
    'pkg/runtime/js/internal/fetch/headers.js',
    'pkg/runtime/js/internal/xhr.js',
    'scripts/run-page-fetch-h2-smoke.mjs',
    'pkg/runtime/eventloop/loop.odin',
    'pkg/runtime/crypto.odin',
    'pkg/runtime/js/internal/crypto/random.js',
    'pkg/runtime/js/internal/url.js',
    'scripts/run-gates.mjs',
    'agents/prompts/pr-gate.md',
    'bench/micro/url.js',
    'pkg/runtime/stdio_posix.odin',
    'tests/stdio/stdio-write.test.mjs',
    'pkg/runtime/globals.odin',
    'pkg/runtime/js/bootstrap/console.js',
    'cmd/lava/main.odin',
    'tests/web/cases/url-parse.js',
    'scripts/run-web-oracle.mjs',
    'pkg/html/parser.odin',
    'tests/dom/cases/void-elements.html',
    'scripts/run-dom-oracle.mjs',
    'pkg/http/http.odin',
    'pkg/adapters/serve.odin',
    'pkg/runtime/page_crawl.odin',
    'pkg/runtime/typed_array_test.odin',
    'pkg/profile/profile.odin',
    'README.md',
  ];

  const allCmds = new Set([
    ...TIERS.L0,
    ...TIERS.L1,
    ...TIERS.L2,
    ...ALWAYS,
    ...probePaths.flatMap((p) => routePaths([p]).targets),
  ]);

  for (const cmd of allCmds) {
    const m = /^make\s+([a-zA-Z0-9_-]+)/.exec(cmd);
    assert.ok(m, `unexpected gate command format: ${cmd}`);
    assert.ok(makeTargets.has(m[1]), `missing Makefile target for gate: ${cmd}`);
  }
});
