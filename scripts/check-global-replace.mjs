// Gate for the spin-forever class — CLI entry point.
//
// A GLOBAL-flag regex reaching a method that loops on RegExpExec never returns under a
// forged `RegExp.prototype.exec`. This gate exists because the claim "no such site
// remains" was asserted in prose five times and was wrong five times; see the header of
// scripts/lib/global-replace-detect.mjs for what each ad-hoc pass missed.
//
// Usage:
//   node scripts/check-global-replace.mjs [root]          # fail on any site not in ALLOWED
//   node scripts/check-global-replace.mjs --list [root]   # report every site, exit 0
//
// The verdict (self-test, unallowed site, stale allowlist entry) is gateReport in the
// detector, where its test pins each refusal in-process. `root` exists for the test,
// which runs this CLI once over a one-site fixture tree to pin the wiring; every real
// caller passes nothing.
import { join, resolve } from 'node:path';
import { scanTree, JS_DIR, gateReport } from './lib/global-replace-detect.mjs';
import { selfTest } from './lib/global-replace-fixtures.mjs';

const listOnly = process.argv.includes('--list');
const rootArg = process.argv.slice(2).find((a) => a !== '--list');
const jsDir = rootArg ? join(resolve(rootArg), 'pkg', 'runtime', 'js') : JS_DIR;

// The self-test runs in every mode, --list included: a list from a blind detector is
// the same reassuring zero.
const report = gateReport({
  selfTestFailures: selfTest(),
  scan: () => scanTree(jsDir),
  list: listOnly,
});
for (const line of report.out) console.log(line);
for (const line of report.err) console.error(line);
process.exit(report.code);
