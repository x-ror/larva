// Package-layer check for the Odin sources under pkg/ and cmd/.
//
// The compiler rejects an import cycle and nothing else, so a package can quietly start
// to know about one it should not: pkg/http about the runtime, an engine package about
// the adapter that embeds it. The layers are written down in LAYERS
// (scripts/lib/odin-graph-check.mjs), and this fails when the sources disagree:
//
//   layer       a file imports a package its own may not (a test may also import
//               pkg/testutil, and nothing but a test may)
//   unlisted    a directory holds Odin sources and is not in LAYERS
//   unresolved  a "lava:" import names no package under pkg/ or cmd/
//   relative    an import without a collection, which hides the package it reaches
//   test-init   a test file's @(init) or @(fini) without #+test, so it runs in lava too
//   stale       LAYERS names a package or an edge the sources no longer have
//
// Usage: node scripts/check-odin-graph.mjs [root]   (exit 1 on any violation)

import { dirname, resolve } from 'node:path';
import { checkOdinGraph } from './lib/odin-graph-check.mjs';

// `root` exists for the test; every real caller passes nothing.
const root = resolve(process.argv[2] ?? dirname(import.meta.dirname));
const violations = checkOdinGraph(root);
if (violations.length > 0) {
  console.error(`Odin package layers: ${violations.length} violation(s):`);
  for (const v of violations) console.error(`  ${v.rule}: ${v.where}  ${v.msg}`);
  process.exit(1);
}
console.log('OK: Odin packages import only the layers below them.');
