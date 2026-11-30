// Rule set of the Odin package-layer check (scripts/check-odin-graph.mjs documents the
// rules). Kept apart from the CLI so the test can run it over fixture trees.

import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

// The layers, lowest first: each package and every in-repo package its non-test files
// may import. CLAUDE.md's layer table says what each one holds; this says who may know
// whom. Adding an edge is a structural change, reviewed as one. An edge nothing uses
// any more is a violation too, so the table cannot keep permissions the code gave up.
export const LAYERS = {
  'pkg/jsc': [],
  'pkg/html': [],
  'pkg/profile': [],
  'pkg/eventloop': [],
  'pkg/picohttpparser': [],
  'pkg/http/cookie': [],
  'pkg/http/proxy': [],
  'pkg/testutil': [],
  'pkg/tls': ['pkg/profile'],
  'pkg/session': ['pkg/http/cookie', 'pkg/http/proxy', 'pkg/profile', 'pkg/tls'],
  'pkg/http': [
    'pkg/http/cookie',
    'pkg/http/proxy',
    'pkg/profile',
    'pkg/eventloop',
    'pkg/picohttpparser',
    'pkg/tls',
    'pkg/session',
  ],
  'pkg/runtime': [
    'pkg/html',
    'pkg/http',
    'pkg/http/cookie',
    'pkg/http/proxy',
    'pkg/jsc',
    'pkg/profile',
    'pkg/eventloop',
    'pkg/session',
  ],
  'pkg/adapters': [
    'pkg/html',
    'pkg/http',
    'pkg/http/cookie',
    'pkg/http/proxy',
    'pkg/runtime',
    'pkg/eventloop',
    'pkg/picohttpparser',
    'pkg/session',
  ],
  'cmd/lava': [
    'pkg/adapters',
    'pkg/html',
    'pkg/http',
    'pkg/runtime',
    'pkg/eventloop',
    'pkg/session',
  ],
};

// What any package's tests may import on top of its own layer.
const TEST_ONLY = ['pkg/testutil'];

// The scanned roots. bench/ is left out: a benchmark is nobody's dependency.
const ROOTS = ['pkg', 'cmd'];

/** Odin sources under `dir`, as repo-relative paths. */
function odinFiles(root, dir) {
  if (!existsSync(join(root, dir))) return [];
  return readdirSync(join(root, dir), { withFileTypes: true }).flatMap((e) => {
    const path = `${dir}/${e.name}`;
    if (e.isDirectory()) return odinFiles(root, path);
    return e.name.endsWith('.odin') ? [path] : [];
  });
}

const packageOf = (file) => file.slice(0, file.lastIndexOf('/'));

/**
 * The paths a source imports, with 1-based lines. Comments and strings are scanned
 * rather than matched away, so an import spelled inside either is not one: Odin block
 * comments nest, and a raw string may hold anything.
 */
export function odinImports(source) {
  const out = [];
  let line = 1;
  let code = ''; // the current statement's code so far, strings left out
  for (let i = 0; i < source.length; i++) {
    const c = source[i];
    const two = source.slice(i, i + 2);
    if (c === '\n' || c === ';') {
      code = '';
      if (c === '\n') line++;
    } else if (two === '//') {
      while (i + 1 < source.length && source[i + 1] !== '\n') i++;
    } else if (two === '/*') {
      let depth = 1;
      i += 2;
      while (i < source.length && depth > 0) {
        const next = source.slice(i, i + 2);
        if (next === '/*') depth++;
        if (next === '*/') depth--;
        if (source[i] === '\n') line++;
        i += next === '/*' || next === '*/' ? 2 : 1;
      }
      i--;
    } else if (c === '"' || c === '`' || c === "'") {
      const start = line;
      let text = '';
      for (i++; i < source.length && source[i] !== c; i++) {
        if (c !== '`' && source[i] === '\\') i++;
        if (source[i] === '\n') line++;
        text += source[i];
      }
      if (/^\s*import(?:\s+\w+)?\s*$/.test(code)) out.push({ path: text, line: start });
      code += '""';
    } else {
      code += c;
    }
  }
  return out;
}

// `odin build` compiles a _test.odin file like any other; what it leaves out is a file
// tagged #+test. Unreferenced procedures are dropped, but an init proc is called at
// startup: one that set SSL_CERT_FILE for pkg/http's tests ran in lava, which then trusted
// the test CA and ignored the operator's.
//
// Matched anywhere, comments included: a false hit costs a tag, a miss costs the above.
// Not seen: a global whose initializer calls something (`@(require) g := f()`).
const INIT_PROC = /@\s*\([^)]*\b(?:init|fini)\b|@\s*(?:init|fini)\b/;

// Whether the file is tagged #+test: the tag counts only above the package clause.
function testOnly(source) {
  const head = source.slice(0, Math.max(source.search(/^package\b/m), 0));
  return /^#\+test\s*$/m.test(head.replace(/\/\*[\s\S]*?\*\//g, ''));
}

/** Every violation in the tree at `root`: `{ rule, where, msg }`. */
export function checkOdinGraph(root, layers = LAYERS) {
  const violations = [];
  const add = (rule, where, msg) => violations.push({ rule, where, msg });
  const files = ROOTS.flatMap((dir) => odinFiles(root, dir)).sort();
  const packages = new Set(files.map(packageOf));
  const used = new Set();

  for (const pkg of packages) {
    if (!layers[pkg]) add('unlisted', pkg, 'not in LAYERS (scripts/lib/odin-graph-check.mjs)');
  }
  for (const pkg of Object.keys(layers)) {
    if (!packages.has(pkg)) add('stale', pkg, 'LAYERS names a package that holds no Odin source');
  }

  for (const file of files) {
    const pkg = packageOf(file);
    const isTest = file.endsWith('_test.odin');
    const source = readFileSync(join(root, file), 'utf8');
    if (isTest && INIT_PROC.test(source) && !testOnly(source)) {
      add('test-init', file, '@(init)/@(fini) in a test file without #+test runs in every build');
    }
    for (const { path, line } of odinImports(source)) {
      const where = `${file}:${line}`;
      // No collection is a relative path, which reaches a package under a name the
      // table cannot see.
      if (!path.includes(':')) {
        add('relative', where, `import "${path}": name in-repo packages as "lava:…"`);
        continue;
      }
      if (!path.startsWith('lava:')) continue;
      const target = path.slice('lava:'.length);
      if (!packages.has(target)) {
        add('unresolved', where, `import "${path}" names no package under pkg/ or cmd/`);
      } else if (layers[pkg]?.includes(target)) {
        if (!isTest) used.add(`${pkg} ${target}`);
      } else if (layers[pkg] && !(isTest && TEST_ONLY.includes(target))) {
        add('layer', where, `${pkg} may not import ${target}`);
      }
    }
  }

  for (const [pkg, targets] of Object.entries(layers)) {
    for (const target of targets) {
      if (packages.has(pkg) && !used.has(`${pkg} ${target}`)) {
        add('stale', pkg, `LAYERS allows ${target}, which no non-test file imports`);
      }
    }
  }
  return violations;
}
