// Which manifest entries a diff can affect: the selection behind
// `scripts/run-mutations.mjs --changed` (`make test-mutation CHANGED=1`).
//
// Split out of the runner so the rule can be tested in-process, as a table of changed
// paths against the entries they select. The runner is a CLI with its whole run at
// module top level, so every selection case used to be a git tree, a commit and a
// subprocess; the cases that pin the wiring (the diff it takes, renames, untracked
// files, the base) stay there.
//
// An entry is kept when the diff touches something it reads:
//   * its `source`
//   * the entry itself (new, or edited, relative to the manifest at the base)
//   * its gate's own files — per kind, below
// and every entry is kept when the machinery changed (MACHINERY), since then no
// entry's previous verdict is evidence. When the table cannot say what a gate reads
// (a `make:` target with no row), the entry is kept: selecting too much costs minutes,
// selecting too little reports a pass nobody earned.
//
// Paths compare by segment, never by string prefix. A package's prefix also claims the
// packages nested under it (pkg/http/ claims pkg/http/cookie/*): before #189 moved the
// event loop out of pkg/runtime, an event-loop test edit selected every pkg/runtime
// entry, 184 where 36 belonged to the edited package (audit F9, one --list run). A
// package's test files are the `*_test.odin` directly in its directory.

import { dirname } from 'node:path';
import { VIEWS as DOM_VIEWS } from './dom-oracle.mjs';

// The runner and what it imports or reads to decide a verdict for every entry. A change
// to any of them selects everything.
export const MACHINERY = [
  'scripts/run-mutations.mjs',
  'scripts/build.sh',
  'scripts/lib/mutation-select.mjs',
  'scripts/lib/hang-bound.mjs',
  'scripts/lib/mutation-cap.mjs',
  'scripts/lib/mutation-quarantine.mjs',
  // which packages an odin: gate builds with leak checking
  'scripts/lib/leak-checked.mjs',
  'scripts/leak-checked.mk',
];

// What decides every case's verdict in an oracle suite, beyond the case's own files.
// The DOM runner imports web-oracle.mjs too (judge, parseKnown), so it is in both.
export const ORACLE_SUITE_FILES = {
  __proto__: null,
  web: ['scripts/run-web-oracle.mjs', 'scripts/lib/web-oracle.mjs', 'tests/web/known-gaps.txt'],
  dom: [
    'scripts/run-dom-oracle.mjs',
    'scripts/lib/dom-oracle.mjs',
    'scripts/lib/web-oracle.mjs',
    'tests/dom/known-gaps.txt',
    // The runner holds corpus gap lines to the recorded corpus views.
    'scripts/lib/html5lib-corpus.mjs',
    'tests/dom/html5lib/chrome.jsonl',
  ],
};

// Data an Odin package's tests compile in (#load, #load_directory) from OUTSIDE the
// package directory, which the package rule below does not see. A path ending in '/'
// claims everything under it. Compiled in, so it is every test of the package that
// reads it, not one: found by grepping the packages' *_test.odin for #load and
// #directory. A package's own `testdata/` needs no row (packageClaims).
export const ODIN_PACKAGE_DATA = {
  __proto__: null,
  // request_headers_test.odin, h2_fingerprint_test.odin, h2_transfer_test.odin
  'pkg/http': ['tests/headers/', 'tests/h2/'],
  // psl_test.odin: the publicsuffix.org vectors
  'pkg/http/cookie': ['pkg/http/cookie/psl/'],
  // fingerprint_test.odin: Chrome 158's ClientHello
  'pkg/tls': ['tests/tls/'],
};

// The files ONE `odin:` test reads at run time (through #directory paths), keyed
// '<pkg>:<test>' as the gate names it. pkg/html's corpus test judges the html5lib corpus
// from the .dat inputs, Chrome's recordings, the Lava pins and known-gaps.txt: a change
// to any of them can flip its verdict while no *_test.odin changed. Another test of the
// package reads none of them, so this is per test, unlike ODIN_PACKAGE_DATA.
export const ODIN_TEST_DATA = {
  __proto__: null,
  'pkg/html:larva_html.html5lib_corpus_matches_chrome': [
    'tests/dom/html5lib/',
    'tests/dom/known-gaps.txt',
  ],
};

// What a `make:<target>` gate builds and reads, per target the manifest uses (and the
// two package targets, whose single-test entries now run as odin: gates but which an
// entry pinning a whole-package property can still name):
// `packages` are Odin packages the recipe tests (each read as an `odin:` gate reads its
// package: test files, testdata/, ODIN_PACKAGE_DATA, and the ODIN_TEST_DATA of every
// test in it, since the target runs them all); `files` are the recipe's scripts, the
// libs they import and the fixtures they serve. Taken from the Makefile recipes and
// the scripts' imports and reads. The Makefile itself counts for every `make:` gate.
// A target missing here keeps its entries on every diff (see selectChanged).
export const MAKE_GATE_INPUTS = {
  __proto__: null,
  'test-http-odin': { packages: ['pkg/http', 'pkg/http/cookie', 'pkg/tls', 'pkg/http/proxy'] },
  'test-html-odin': { packages: ['pkg/html'] },
  // A type-check of every package the runtime imports, on three targets: any Odin
  // source can change its answer.
  'check-runtime': { files: ['pkg/'] },
  'test-fetch-html-smoke': {
    files: [
      'scripts/run-fetch-html-smoke.mjs',
      'scripts/lib/smoke.mjs',
      'scripts/lib/dom-oracle.mjs',
      'scripts/lib/web-oracle.mjs',
      // the navigation cases it serves, and their #serialize views
      'tests/dom/cases/',
      // the h2 origin's certificate and key (lib/smoke.mjs H2_TESTDATA)
      'pkg/http/testdata/h2/',
    ],
  },
  'test-page-fetch-h2-smoke': {
    files: [
      'scripts/run-page-fetch-h2-smoke.mjs',
      'scripts/lib/smoke.mjs',
      'scripts/lib/web-oracle.mjs',
      'tests/headers/',
      'pkg/http/testdata/h2/',
    ],
  },
  'test-bench-pages-smoke': { files: ['scripts/run-bench-pages-smoke.sh', 'bench/pages/'] },
};

/**
 * Whether `path` is `claim` or lies under it, by whole path segments: a claim ending in
 * '/' is a directory, anything else one file. `pkg/http/` claims pkg/http/x.odin and
 * pkg/http/cookie/y.odin; `pkg/ht` claims neither.
 * @param {string} path  repo-relative, '/'-separated
 * @param {string} claim
 */
export function under(path, claim) {
  return claim.endsWith('/') ? path.startsWith(claim) : path === claim;
}

// A case's own files, named as its runner names them: run-web-oracle.mjs reads
// cases/<case>.js and .expected and pins known/<case>.lava; run-dom-oracle.mjs reads
// cases/<case>.html and .expected and pins one known/<case>.<view>.lava per view, with
// the views from the lib it uses. Exact paths, never a prefix: dom case names carry
// dots (x.page), so a prefix of x.page.tree.lava would also claim a case named x.
export function oracleCaseFiles(suite, name) {
  if (suite === 'web') {
    return [
      `tests/web/cases/${name}.js`,
      `tests/web/cases/${name}.expected`,
      `tests/web/known/${name}.lava`,
    ];
  }
  return [
    `tests/dom/cases/${name}.html`,
    `tests/dom/cases/${name}.expected`,
    ...DOM_VIEWS.map((v) => `tests/dom/known/${name}.${v}.lava`),
  ];
}

// A page case's sidecar scripts, cases/<case>.<x>.js (tests/dom/README.md: pageScript
// serves them to Chrome, `lava page` reads them beside the case). <x> holds no dot, so
// x.page.1.js is x.page's and never x's.
export function isDomSidecar(name, path) {
  const prefix = `tests/dom/cases/${name}.`;
  if (!path.startsWith(prefix) || !path.endsWith('.js')) return false;
  const x = path.slice(prefix.length, -'.js'.length);
  return x !== '' && !x.includes('.') && !x.includes('/');
}

const norm = (p) => p.replace(/\\/g, '/').replace(/^\.\//, '').replace(/\/+$/, '');

// Does a change to `f` reach a test of Odin package `pkg`? Its own *_test.odin (directly
// in the directory: pkg/http does not own pkg/http/cookie's), its testdata/,
// and the data ODIN_PACKAGE_DATA says it compiles in.
function packageClaims(pkg, f) {
  if (f.endsWith('_test.odin') && dirname(f) === pkg) return true;
  if (under(f, `${pkg}/testdata/`)) return true;
  return (ODIN_PACKAGE_DATA[pkg] ?? []).some((c) => under(f, c));
}

/**
 * The entries of `entries` that a diff touching `changed` can affect.
 * @param {object[]} entries  manifest entries (already validated)
 * @param {{changed: Set<string>, before: Set<string>}} diff  repo-relative changed paths,
 *   and JSON.stringify of every entry as it stood at the base
 * @returns {{machinery: string[], kept: object[]}} `machinery` names the changed
 *   machinery files; when it is non-empty `kept` is every entry
 */
export function selectChanged(entries, { changed, before }) {
  const machinery = MACHINERY.filter((f) => changed.has(f));
  if (machinery.length > 0) return { machinery, kept: entries };
  const paths = [...changed];
  const touches = (claims) => paths.some((f) => claims(f));
  const makefileChanged = changed.has('Makefile');
  const suiteChanged = {
    __proto__: null,
    web: ORACLE_SUITE_FILES.web.some((p) => changed.has(p)),
    dom: ORACLE_SUITE_FILES.dom.some((p) => changed.has(p)),
  };
  const testData = (key) => ODIN_TEST_DATA[key] ?? [];
  const affected = (m) => {
    if (changed.has(norm(m.source))) return true;
    if (!before.has(JSON.stringify(m))) return true;
    const [kind, ...rest] = m.gate.split(':');
    if (kind === 'make') {
      if (makefileChanged) return true;
      const inputs = MAKE_GATE_INPUTS[rest.join(':')];
      if (inputs === undefined) return true;
      const pkgs = inputs.packages ?? [];
      const data = Object.keys(ODIN_TEST_DATA)
        .filter((k) => pkgs.includes(k.slice(0, k.indexOf(':'))))
        .flatMap(testData);
      return touches(
        (f) =>
          pkgs.some((p) => packageClaims(p, f)) ||
          (inputs.files ?? []).some((c) => under(f, c)) ||
          data.some((c) => under(f, c)),
      );
    }
    if (kind === 'web' || kind === 'dom') {
      if (suiteChanged[kind]) return true;
      const name = rest.join(':');
      if (oracleCaseFiles(kind, name).some((p) => changed.has(p))) return true;
      return kind === 'dom' && touches((f) => isDomSidecar(name, f));
    }
    if (kind === 'node-test') return changed.has(norm(rest.join(':')));
    if (kind === 'odin') {
      const pkg = norm(rest[0]);
      const data = testData(`${pkg}:${rest.slice(1).join(':')}`);
      return touches((f) => packageClaims(pkg, f) || data.some((c) => under(f, c)));
    }
    return false;
  };
  return { machinery, kept: entries.filter(affected) };
}
