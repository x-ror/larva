#!/usr/bin/env node
// Agent system — path → gate routing.
//
// Generates the effective route table from changed paths. Source of truth is
// this script + Makefile/ci awareness; agents/prompts/pr-gate-reference/gates.md
// documents it and is kept in step by hand.
//
// Usage:
//   node runtime/gates/route-gates.mjs [--tier L0|L1|L2] [path ...]
//   node runtime/gates/route-gates.mjs --from-git
//   node runtime/gates/route-gates.mjs --list-tiers

import { execFileSync } from 'node:child_process';
import { readFileSync, existsSync } from 'node:fs';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

const MUTATION_CHANGED = 'make test-mutation CHANGED=1';

/** @type {Record<string, string[]>} */
export const TIERS = {
  L0: [
    'make check-primordials',
    'make check-actions',
    'make check-md',
    'make fmt',
    'make test-scripts',
    'make check-js',
    'make test-odin',
    'make test-odin-serial',
  ],
  L1: [
    'make check',
    'make test-web',
    'make test-dom',
    'make test-eventloop-odin',
    'make test-html-odin',
    'make test-http-odin',
    'make test-fetch-html-smoke',
    'make test-page-fetch-h2-smoke',
    'make test-serve-smoke',
    'make test-bench-pages-smoke',
    'make test-stdio',
    'make bench-gate',
  ],
  L2: ['make test-mutation'],
};

/**
 * Always-run mechanical set for any diff that is not prose only (an empty one included).
 * Runs Odin type-check, binary build, the Odin tests of cmd/lava, pkg/runtime,
 * pkg/adapters and pkg/jsc (threaded), the serial lane (the *_serial_test.odin tests on
 * one runner thread), and the Chrome Web oracle.
 */
export const ALWAYS = [
  'make check',
  'make build',
  'make test-odin',
  'make test-odin-serial',
  'make test-web',
];

// Prose: the paths scripts/ci-scope.mjs reads as docs. A diff of nothing else cannot
// move a build or a suite, so it skips ALWAYS (an agent prompt still routes the node
// suite through its own row below, for the mirror test).
const PROSE = [/\.md$/, /^docs\//, /^LICENSE$/, /^NOTICE$/];
const isProse = (p) => PROSE.some((re) => re.test(p));

/**
 * Route rules: each entry is { re: RegExp, targets: string[], predicate?: string }
 * Paths use forward slashes. `**` means any path segment(s) including empty.
 */
function globToRe(pat) {
  // Fix invalid whole-segment **.js style: treat ** as .* path segments.
  let s = pat.replace(/\\/g, '/');
  // `pkg/runtime/js/**.js` → match any .js under that tree
  s = s.replace(/\*\*\./g, '**/*.');
  const parts = [];
  let i = 0;
  while (i < s.length) {
    if (s.startsWith('**/', i)) {
      parts.push('(?:.*/)?');
      i += 3;
    } else if (s.startsWith('**', i)) {
      parts.push('.*');
      i += 2;
    } else if (s[i] === '*') {
      parts.push('[^/]*');
      i += 1;
    } else if (s[i] === '?') {
      parts.push('[^/]');
      i += 1;
    } else if (s[i] === '{') {
      const end = s.indexOf('}', i);
      const alts = s.slice(i + 1, end).split(',');
      parts.push('(?:' + alts.map((a) => a.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|') + ')');
      i = end + 1;
    } else {
      parts.push(s[i].replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
      i += 1;
    }
  }
  return new RegExp('^' + parts.join('') + '$');
}

/** @type {{ re: RegExp | null, targets: string[], predicate?: string }[]} */
const ROUTES = [
  {
    re: globToRe('pkg/runtime/buffer*.odin'),
    targets: ['make test-odin', 'make test-web', 'make bench-gate'],
  },
  {
    re: globToRe('pkg/runtime/typed_array.odin'),
    targets: ['make test-odin', 'make test-web', 'make bench-gate'],
  },
  {
    re: globToRe('pkg/jsc/**'),
    targets: ['make test-odin', 'make test-web', 'make bench-gate'],
  },
  {
    // The response-head parser both HTTP stacks share (`fetch.odin` and `pkg/http` / `lava serve`).
    re: globToRe('**/picohttpparser/**'),
    // `lava serve` parses its request heads with it, so the serve smoke runs too.
    targets: [
      'make test-http-odin',
      'make test-fetch-html-smoke',
      'make test-odin',
      'make test-serve-smoke',
    ],
  },
  {
    // The BoringSSL client and the network session every pkg/http request goes through.
    re: globToRe('pkg/{tls,session}/**'),
    targets: [
      'make test-http-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
      'make test-odin',
      'make test-serve-smoke',
    ],
  },
  {
    re: globToRe('pkg/runtime/fetch*.odin'),
    targets: [
      'make test-web',
      'make test-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
    ],
  },
  {
    re: globToRe('**/js/internal/fetch.js'),
    targets: [
      'make test-web',
      'make test-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
    ],
  },
  {
    re: globToRe('**/js/internal/fetch/*.js'),
    targets: [
      'make test-web',
      'make test-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
    ],
  },
  {
    re: globToRe('**/js/internal/xhr.js'),
    targets: ['make test-web', 'make test-odin', 'make test-page-fetch-h2-smoke'],
  },
  {
    re: globToRe('scripts/run-page-fetch-h2-smoke.mjs'),
    targets: ['make test-page-fetch-h2-smoke'],
  },
  {
    re: globToRe('scripts/run-fetch-html-smoke.mjs'),
    targets: ['make test-fetch-html-smoke'],
  },
  // The smokes' shared plumbing: a change there is a change to every smoke importing it.
  {
    re: globToRe('scripts/lib/smoke.mjs'),
    targets: ['make test-fetch-html-smoke', 'make test-page-fetch-h2-smoke', 'make test-serve-smoke'],
  },
  {
    re: globToRe('pkg/eventloop/**'),
    targets: ['make test-eventloop-odin', 'make test-web'],
  },
  {
    re: globToRe('pkg/runtime/crypto.odin'),
    targets: ['make test-odin', 'make test-web'],
  },
  {
    re: globToRe('**/js/internal/crypto/*.js'),
    targets: ['make test-odin', 'make test-web'],
  },
  {
    re: globToRe('pkg/runtime/js/**/*.js'),
    targets: ['make check-js', 'make check-primordials', 'make test-web'],
  },
  {
    re: globToRe(
      '**/js/internal/{url,idna,punycode,encoding,blob,file,structured_clone,event_target}.js',
    ),
    targets: ['make bench-gate'],
  },
  {
    re: globToRe('scripts/**'),
    targets: ['make test-scripts'],
  },
  {
    re: globToRe('{runtime,agents,.claude}/**'),
    targets: ['make test-scripts'],
  },
  {
    // Each the whole of one gate: `make fmt` runs fmt-if.mjs, check-actions is actionlint.
    re: globToRe('scripts/fmt-if.mjs'),
    targets: ['make fmt'],
  },
  {
    re: globToRe('scripts/check-actions.mjs'),
    targets: ['make check-actions'],
  },
  {
    // The manifest itself: an entry added or changed is what CHANGED=1 re-applies.
    re: globToRe('tests/mutation-manifest.json'),
    targets: [MUTATION_CHANGED],
  },
  {
    re: globToRe('bench/**'),
    targets: ['make bench-gate'],
  },
  {
    re: globToRe('Makefile'),
    targets: ['__ALL__'],
  },
  {
    re: globToRe('.github/{workflows,actions}/**'),
    targets: ['make check-actions', '__ALL__'],
  },
  {
    re: globToRe('pkg/runtime/stdio*.odin'),
    targets: ['make test-stdio'],
  },
  {
    re: globToRe('tests/stdio/**'),
    targets: ['make test-stdio'],
  },
  {
    re: globToRe('pkg/runtime/{globals,runtime}.odin'),
    targets: ['make test-web'],
  },
  {
    // The Window-profile oracle (tests/web): every shared Web API module, the
    // bootstrap a page runs through, and the suite's own runner, shim and cases.
    re: globToRe('pkg/runtime/js/{internal,bootstrap}/**'),
    targets: ['make test-web'],
  },
  {
    re: globToRe('cmd/lava/main.odin'),
    targets: ['make test-web', 'make test-dom'],
  },
  {
    re: globToRe('tests/web/**'),
    targets: ['make test-web'],
  },
  {
    re: globToRe('scripts/{run-web-oracle.mjs,lib/web-oracle.mjs}'),
    targets: ['make test-web'],
  },
  {
    // The DOM oracle (tests/dom): the parser, `lava html` CLI, and `lava fetch` smoke.
    re: globToRe('pkg/html/**'),
    targets: ['make test-html-odin', 'make test-dom', 'make test-fetch-html-smoke'],
  },
  {
    re: globToRe('tests/dom/**'),
    targets: ['make test-dom'],
  },
  {
    re: globToRe('scripts/{run-dom-oracle.mjs,lib/dom-oracle.mjs,lib/web-oracle.mjs}'),
    targets: ['make test-dom'],
  },
  {
    // The html5lib corpus: judged in-process by pkg/html's html5lib_corpus_matches_chrome
    // (make test-html-odin), not by make test-dom, which runs the hand cases. Its
    // recordings, pins, .dat inputs and gap lines are that test's data; the corpus
    // library, generator and recorder write them. The gap list and the library are read
    // by the DOM runner too (a corpus gap line must name a recorded case and view).
    re: globToRe('tests/dom/html5lib/**'),
    targets: ['make test-html-odin', 'make test-dom'],
  },
  {
    re: globToRe(
      '{tests/dom/known-gaps.txt,scripts/lib/html5lib-corpus.mjs,scripts/gen-html5lib-cases.mjs,scripts/record-dom.mjs}',
    ),
    targets: ['make test-html-odin', 'make test-dom'],
  },
  {
    // The wire oracle: pkg/http's tests #load the request headers and the h2 preface,
    // pkg/tls's the ClientHello (test-http-odin runs both), and the h2 smoke compares
    // every stream with tests/headers.
    re: globToRe('tests/headers/**'),
    targets: ['make test-http-odin', 'make test-page-fetch-h2-smoke'],
  },
  {
    re: globToRe('tests/{tls,h2}/**'),
    targets: ['make test-http-odin'],
  },
  {
    // Linux only, as the transport is; make check type-checks pkg/http but runs nothing.
    re: globToRe('pkg/http/**'),
    targets: ['make test-http-odin', 'make test-fetch-html-smoke', 'make test-page-fetch-h2-smoke'],
  },
  {
    re: globToRe('pkg/adapters/**'),
    targets: ['make test-odin', 'make test-serve-smoke'],
  },
  {
    re: globToRe('{pkg/runtime/page_driver.odin,scripts/run-serve-smoke.mjs}'),
    targets: ['make test-odin', 'make test-serve-smoke'],
  },
  {
    re: globToRe('pkg/runtime/page*.odin'),
    targets: ['make test-bench-pages-smoke', 'make test-dom'],
  },
  {
    re: globToRe('bench/pages/**'),
    targets: ['make test-bench-pages-smoke', 'make test-dom'],
  },
  {
    re: globToRe('pkg/runtime/*_test.odin'),
    targets: ['make test-odin'],
  },
  {
    // Helpers the Odin tests of several packages share (the descriptor census).
    re: globToRe('pkg/testutil/**'),
    targets: ['make test-odin', 'make test-odin-serial'],
  },
  {
    re: globToRe('pkg/profile/**'),
    targets: [
      'make test-http-odin',
      'make test-fetch-html-smoke',
      'make test-page-fetch-h2-smoke',
      'make test-web',
    ],
  },
  {
    // Predicate: mutation-manifest sources — loaded at route time
    re: null,
    targets: ['make test-mutation CHANGED=1'],
    predicate: 'mutation-source',
  },
];

function mutationSources() {
  const p = join(ROOT, 'tests/mutation-manifest.json');
  if (!existsSync(p)) return new Set();
  const m = JSON.parse(readFileSync(p, 'utf8'));
  return new Set((m.mutations || []).map((x) => x.source.replace(/\\/g, '/')));
}

/**
 * @param {string[]} paths repo-relative
 * @returns {{ targets: string[], matched: object[], nonCi: string[] }}
 */
export function routePaths(paths) {
  const mut = mutationSources();
  const norm = paths.map((p) => p.replace(/\\/g, '/').replace(/^\.\//, ''));
  const proseOnly = norm.length > 0 && norm.every(isProse);
  const targets = new Set(proseOnly ? [] : ALWAYS);
  const matched = [];

  for (const p of norm) {
    if (mut.has(p)) {
      // CHANGED=1: only the entries this diff can affect. The full manifest is 500+
      // entries and most of them rebuild bin/lava; routing all of them for an edit
      // to one source made the gate the thing people skipped. The runner widens to
      // every entry by itself when its own machinery changed.
      targets.add(MUTATION_CHANGED);
      matched.push({ path: p, targets: [MUTATION_CHANGED], via: 'mutation-manifest' });
    }
    for (const r of ROUTES) {
      if (r.predicate === 'mutation-source') continue;
      if (r.re && r.re.test(p)) {
        for (const t of r.targets) targets.add(t);
        matched.push({ path: p, targets: r.targets, via: r.re.toString() });
      }
    }
    // Any .js/.mjs/.cjs under scripts/tests/bench/runtime/pkg also wants check-js
    if (
      /\.(js|mjs|cjs)$/.test(p) &&
      /^(pkg\/runtime\/js|tests|scripts|bench|runtime)\//.test(p)
    ) {
      targets.add('make check-js');
    }
    if (p.endsWith('.md')) targets.add('make check-md');
    if (p.endsWith('.odin')) targets.add('make fmt');
  }

  if (targets.has('__ALL__')) {
    // Expand to L0+L1+L2 unique
    for (const t of [...TIERS.L0, ...TIERS.L1, ...TIERS.L2]) targets.add(t);
    targets.delete('__ALL__');
  }

  const nonCi = ['make bench-gate', 'make test-mutation'].filter((t) => targets.has(t));

  return { targets: [...targets], matched, nonCi };
}

function gitChanged() {
  try {
    const out = execFileSync('git', ['diff', '--name-only', 'HEAD'], {
      cwd: ROOT,
      encoding: 'utf8',
    });
    const untracked = execFileSync('git', ['ls-files', '--others', '--exclude-standard'], {
      cwd: ROOT,
      encoding: 'utf8',
    });
    return [...out.split('\n'), ...untracked.split('\n')].map((s) => s.trim()).filter(Boolean);
  } catch {
    return [];
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args[0] === '--list-tiers') {
    console.log(JSON.stringify(TIERS, null, 2));
    return;
  }
  let paths = args;
  let tierFilter = null;
  if (args[0] === '--from-git') {
    paths = gitChanged();
  } else if (args[0] === '--tier') {
    tierFilter = args[1];
    paths = args.slice(2);
  }
  if (paths[0] === '--from-git') paths = gitChanged();

  const result = routePaths(paths);
  if (tierFilter && TIERS[tierFilter]) {
    const allowed = new Set(TIERS[tierFilter]);
    result.targets = result.targets.filter((t) => allowed.has(t) || ALWAYS.includes(t));
  }
  console.log(JSON.stringify({ paths, ...result }, null, 2));
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) main();
