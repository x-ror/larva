#!/usr/bin/env node
// Agent system — case-count floors — assert oracle/bench file counts against case-counts.json.
// Usage: node runtime/gates/assert-case-counts.mjs [--all | bench | <suite-or-record-key>]
//
// Where it runs: `make check-js` (and so CI's checks job on every non-docs change), through
// assert-case-counts.test.mjs's "--all passes against current tree". No runner sources it:
// run-web-oracle.mjs and run-dom-oracle.mjs read their own floor from case-counts.json
// (scripts/lib/web-oracle.mjs caseFloor) and gen-html5lib-cases.test.mjs the .dat floor.
// The corpus record floor and the bench floor are checked HERE ONLY. The suite floors
// are checked twice, deliberately: the runners' copy honours ORACLE_CASE_FLOOR for a
// throwaway suite, this one reads no environment.
//
// Two kinds of floor. `suites` counts the files in a directory that match its globs:
// one case per file. `records` counts the records of a line-oriented file (JSON Lines),
// for a corpus stored as one recording per line rather than one file per case
// (tests/dom/html5lib/chrome.jsonl): `min_records` is the floor, and `header: true`
// says the first line describes the file and is not a record. Every counted line must
// parse as a JSON object, so a truncated or hand-mangled line fails rather than counts.
//
// The checks are exported and take the tree's root, so runtime/gates/assert-case-counts.test.mjs
// runs them against a fixture below its floor instead of reading this file's text.

import { readdirSync, readFileSync, statSync, existsSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const MANIFEST = join(ROOT, 'runtime/gates/case-counts.json');
const SEE = '(see runtime/gates/case-counts.json)';

function countMatches(dir, globs) {
  if (!existsSync(dir)) return 0;
  const names = readdirSync(dir);
  let n = 0;
  for (const name of names) {
    const p = join(dir, name);
    if (!statSync(p).isFile()) continue;
    for (const g of globs) {
      // only *.ext style
      if (g.startsWith('*.') && name.endsWith(g.slice(1))) {
        n++;
        break;
      }
    }
  }
  return n;
}

/** Why the suite directory `key` under `root` is below its floor, or null. */
export function suiteFailure(root, key, spec) {
  const n = countMatches(join(root, key), spec.globs || ['*.js']);
  if (n < spec.min) {
    return `gate-integrity case-count: ${key} has ${n} cases, expected >= ${spec.min} ${SEE}`;
  }
  return null;
}

/**
 * Why the record file `key` under `root` is below its floor or malformed, or null. A
 * record is a line; the file's final newline ends the last one, so it is not a blank
 * record, but a blank line anywhere else is malformed.
 */
export function recordsFailure(root, key, spec) {
  const file = join(root, key);
  if (!existsSync(file)) return `gate-integrity record-count: ${key} does not exist ${SEE}`;
  const text = readFileSync(file, 'utf8');
  const lines = text.split('\n');
  if (lines[lines.length - 1] === '') lines.pop();
  for (let i = 0; i < lines.length; i++) {
    let v;
    try {
      v = JSON.parse(lines[i]);
    } catch {
      v = null;
    }
    if (v === null || typeof v !== 'object' || Array.isArray(v)) {
      return `gate-integrity record-count: ${key}:${i + 1} is not a JSON object ${SEE}`;
    }
  }
  const n = lines.length - (spec.header && lines.length > 0 ? 1 : 0);
  if (n < spec.min_records) {
    return `gate-integrity record-count: ${key} has ${n} records, expected >= ${spec.min_records} ${SEE}`;
  }
  return null;
}

function assertSuite(key, spec) {
  const why = suiteFailure(ROOT, key, spec);
  if (why) {
    console.error(why);
    process.exit(1);
  }
  console.log(`case-count ok: ${key} >= ${spec.min}`);
}

function assertRecords(key, spec) {
  const why = recordsFailure(ROOT, key, spec);
  if (why) {
    console.error(why);
    process.exit(1);
  }
  console.log(`record-count ok: ${key} >= ${spec.min_records}`);
}

function assertBench(spec) {
  let n = 0;
  for (const d of spec.dirs || []) {
    const dir = join(ROOT, d);
    if (!existsSync(dir)) continue;
    for (const name of readdirSync(dir)) {
      if ((spec.exclude || []).includes(name)) continue;
      if (name.endsWith('.js')) n++;
    }
  }
  if (n < spec.min_files) {
    console.error(
      `gate-integrity bench-count: found ${n} bench files, expected >= ${spec.min_files}`,
    );
    process.exit(1);
  }
  console.log(`bench-count ok: ${n} >= ${spec.min_files}`);
}

function main(arg) {
  const manifest = JSON.parse(readFileSync(MANIFEST, 'utf8'));
  if (arg === '--all') {
    for (const [key, spec] of Object.entries(manifest.suites || {})) assertSuite(key, spec);
    for (const [key, spec] of Object.entries(manifest.records || {})) assertRecords(key, spec);
    if (manifest.bench) assertBench(manifest.bench);
    return;
  }
  if (arg === 'bench') {
    assertBench(manifest.bench);
    return;
  }
  if (manifest.suites?.[arg]) return assertSuite(arg, manifest.suites[arg]);
  if (manifest.records?.[arg]) return assertRecords(arg, manifest.records[arg]);
  console.error(`unknown suite key: ${arg}`);
  process.exit(2);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv[2] || '--all');
}
