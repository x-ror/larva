import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { routePaths, ALWAYS, TIERS } from './route-gates.mjs';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

// The always-set by name, not by the imported ALWAYS: a loop over the table restates it,
// so a target dropped from it would pass. A data file (the manifest, a gap list) is not
// prose either, and must not skip the set.
const ALWAYS_LITERAL = [
  'make check',
  'make build',
  'make test-odin',
  'make test-odin-serial',
  'make test-web',
];

test('the always-set is routed for any path that is not prose, and for no paths at all', () => {
  for (const paths of [
    ['pkg/runtime/page.odin'],
    ['README.md', 'scripts/ci-scope.mjs'],
    ['tests/mutation-manifest.json'],
    ['tests/web/known-gaps.txt'],
    [],
  ]) {
    const t = routePaths(paths).targets;
    for (const g of ALWAYS_LITERAL) assert.ok(t.includes(g), `${JSON.stringify(paths)} lacks ${g}`);
  }
});

// A prose change cannot move a build, an Odin test or an oracle; the always-set used to
// send gate-runner through minutes of them for a README edit (CI's own scope for the
// same change is docs: lints only).
test('a prose-only change routes the markdown lint and nothing else', () => {
  assert.deepEqual(
    routePaths(['README.md', 'docs/LARVA.md', 'CLAUDE.md']).targets,
    ['make check-md'],
    'a prose-only change routed more than the markdown lint',
  );
  // An agent prompt is prose too, but agents-mirror.test.mjs checks the specialists and
  // their .claude/agents copy against each other: both sides route the node suite (and
  // whatever their own mutation entries route), still without the always-set.
  for (const p of ['agents/specialists/gate-runner.md', '.claude/agents/gate-runner.md']) {
    const t = routePaths([p]).targets;
    assert.ok(t.includes('make test-scripts'), `${p} does not route make test-scripts`);
    for (const g of ALWAYS) assert.ok(!t.includes(g), `${p} routed ${g}`);
  }
});

test('the wire recordings route the suites that read them', () => {
  // pkg/http's request-header test #loads tests/headers, and the h2 smoke compares every
  // stream with it; pkg/tls and pkg/http #load the ClientHello and the h2 preface.
  const h = routePaths(['tests/headers/chrome-158-linux.h2.json']).targets;
  for (const g of ['make test-http-odin', 'make test-page-fetch-h2-smoke']) {
    assert.ok(h.includes(g), `tests/headers does not route ${g}`);
  }
  for (const p of ['tests/tls/chrome-158-linux.clienthello.hex', 'tests/h2/chrome-158-linux.preface.hex']) {
    assert.ok(routePaths([p]).targets.includes('make test-http-odin'), `${p} does not route make test-http-odin`);
  }
});

test('the mutation manifest, fmt-if and the workflow linter route the gates that run them', () => {
  const route = (p) => routePaths([p]).targets;
  assert.ok(
    route('tests/mutation-manifest.json').includes('make test-mutation CHANGED=1'),
    'tests/mutation-manifest.json does not route the changed mutation run',
  );
  assert.ok(route('scripts/fmt-if.mjs').includes('make fmt'), 'scripts/fmt-if.mjs does not route make fmt');
  assert.ok(
    route('scripts/check-actions.mjs').includes('make check-actions'),
    'scripts/check-actions.mjs does not route make check-actions',
  );
});

test('loader.js routes web oracle and js checks', () => {
  const r = routePaths(['pkg/runtime/js/bootstrap/loader.js']);
  assert.ok(r.targets.includes('make test-web'));
  assert.ok(r.targets.includes('make check-js'));
  assert.ok(r.targets.includes('make check-primordials'));
});

test('buffer path routes test-odin, web oracle, and bench-gate (non-CI)', () => {
  const r = routePaths(['pkg/runtime/buffer.odin']);
  assert.ok(r.targets.includes('make test-odin'));
  assert.ok(r.targets.includes('make test-web'));
  assert.ok(r.targets.includes('make bench-gate'));
  assert.ok(r.nonCi.includes('make bench-gate'));
});

test('bench path routes bench-gate, reported as non-CI', () => {
  const r = routePaths(['bench/micro/url.js']);
  assert.ok(r.targets.includes('make bench-gate'));
  assert.ok(r.nonCi.includes('make bench-gate'));
});

test('the always-set runs every package\'s Odin tests, the serial lane and the web oracle', () => {
  const t = routePaths(['pkg/runtime/page.odin']).targets;
  for (const g of ['make test-odin', 'make test-odin-serial', 'make test-web']) assert.ok(t.includes(g), g);
  for (const g of ['make test']) assert.ok(!t.includes(g), g);
});

test('fetch internals and xhr route test-web, test-odin, and test-page-fetch-h2-smoke', () => {
  for (const p of [
    'pkg/runtime/fetch.odin',
    'pkg/runtime/js/internal/fetch.js',
    'pkg/runtime/js/internal/fetch/headers.js',
    'pkg/runtime/js/internal/fetch/body.js',
  ]) {
    const t = routePaths([p]).targets;
    for (const g of [
      'make test-web',
      'make test-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
    ])
      assert.ok(t.includes(g), p + ' ' + g);
  }
  const xt = routePaths(['pkg/runtime/js/internal/xhr.js']).targets;
  for (const g of ['make test-web', 'make test-odin', 'make test-page-fetch-h2-smoke'])
    assert.ok(xt.includes(g), 'xhr.js ' + g);
  assert.ok(
    routePaths(['scripts/run-page-fetch-h2-smoke.mjs']).targets.includes(
      'make test-page-fetch-h2-smoke',
    ),
  );
});

test('crypto internals route test-odin and test-web', () => {
  for (const p of ['pkg/runtime/crypto.odin', 'pkg/runtime/js/internal/crypto/random.js']) {
    const t = routePaths([p]).targets;
    for (const g of ['make test-odin', 'make test-web']) assert.ok(t.includes(g), p + ' ' + g);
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
  for (const p of [
    'pkg/picohttpparser/picohttpparser.odin',
    'pkg/session/session.odin',
    'pkg/tls/tls.odin',
  ]) {
    const t = routePaths([p]).targets;
    for (const g of [
      'make test-http-odin',
      'make test-fetch-html-smoke',
      'make test-odin',
      'make test-serve-smoke',
    ])
      assert.ok(t.includes(g), p + ' does not route ' + g);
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

// The html5lib corpus is judged by pkg/html's in-process test, not by make test-dom
// (hand cases only): its recordings, pins, inputs, gap lines and tooling must reach it.
test('the html5lib corpus and its tooling route pkg/html\'s Odin tests', () => {
  for (const p of [
    'tests/dom/html5lib/chrome.jsonl',
    'tests/dom/html5lib/lava-pins.jsonl',
    'tests/dom/html5lib/tests1.dat',
    'tests/dom/known-gaps.txt',
    'scripts/lib/html5lib-corpus.mjs',
    'scripts/gen-html5lib-cases.mjs',
    'scripts/record-dom.mjs',
  ]) {
    assert.ok(routePaths([p]).targets.includes('make test-html-odin'), `${p} does not route make test-html-odin`);
  }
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

test('pkg/adapters and page_driver route the serve smoke and test-bench-pages-smoke', () => {
  for (const p of [
    'pkg/adapters/serve.odin',
    'pkg/runtime/page_driver.odin',
    'pkg/adapters/serve_lifecycle_test.odin',
    'scripts/run-serve-smoke.mjs',
  ]) {
    const t = routePaths([p]).targets;
    assert.ok(t.includes('make test-serve-smoke'), p);
    assert.ok(t.includes('make test-odin'), p);
  }
  for (const p of ['pkg/runtime/page_driver.odin', 'pkg/runtime/page.odin', 'bench/pages/main.odin']) {
    const pt = routePaths([p]).targets;
    assert.ok(pt.includes('make test-bench-pages-smoke'), p);
    assert.ok(pt.includes('make test-dom'), p);
  }
});

// The smokes share scripts/lib/smoke.mjs, so a change there is a change to each of them;
// and each smoke script routes its own target, as the serve and h2 ones already did.
test('the smoke helper routes every smoke that imports it', () => {
  const t = routePaths(['scripts/lib/smoke.mjs']).targets;
  for (const smoke of [
    'make test-fetch-html-smoke',
    'make test-page-fetch-h2-smoke',
    'make test-serve-smoke',
  ]) {
    assert.ok(t.includes(smoke), `scripts/lib/smoke.mjs does not route ${smoke}`);
  }
  assert.ok(
    routePaths(['scripts/run-fetch-html-smoke.mjs']).targets.includes('make test-fetch-html-smoke'),
    'scripts/run-fetch-html-smoke.mjs does not route its own smoke',
  );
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
    'pkg/picohttpparser/picohttpparser.odin',
    'pkg/tls/tls.odin',
    'pkg/runtime/fetch.odin',
    'pkg/runtime/js/internal/fetch.js',
    'pkg/runtime/js/internal/fetch/headers.js',
    'pkg/runtime/js/internal/xhr.js',
    'scripts/run-page-fetch-h2-smoke.mjs',
    'pkg/eventloop/loop.odin',
    'pkg/runtime/crypto.odin',
    'pkg/runtime/js/internal/crypto/random.js',
    'pkg/runtime/js/internal/url.js',
    'scripts/check-actions.mjs',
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
    'pkg/runtime/page_driver.odin',
    'pkg/runtime/vm_pool_test.odin',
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

// TIERS is what a Makefile or workflow change expands to (__ALL__): a target the routing
// can ask for but TIERS lacks is one that expansion silently never names. Every tracked path is
// routed, so a target dropped from TIERS while a route still names it fails here.
test('every gate a path or the always-set can route to is in TIERS', () => {
  // Routed forms TIERS holds under another name, or that are not gates of their own.
  const viaTier = {
    __proto__: null,
    'make test-mutation CHANGED=1': 'make test-mutation', // the full form covers the narrow one
    'make build': null, // a prerequisite every bin/lava gate builds through, not a gate
  };
  const tiers = new Set([...TIERS.L0, ...TIERS.L1, ...TIERS.L2]);
  const paths = spawnSync('git', ['ls-files'], { cwd: ROOT, encoding: 'utf8' }).stdout.trim().split('\n');
  assert.ok(paths.length > 100, 'git ls-files listed almost nothing: the check would prove nothing');
  const routed = new Set(ALWAYS);
  for (const p of paths) for (const t of routePaths([p]).targets) routed.add(t);
  for (const t of routed) {
    const want = t in viaTier ? viaTier[t] : t;
    if (want !== null) assert.ok(tiers.has(want), `${t} is routed but missing from TIERS`);
  }
});
