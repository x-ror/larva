// Which Odin packages the mutation gate builds with leak checking: the Makefile's
// LEAK_CHECKED_PKGS, read from the one file that defines it (scripts/leak-checked.mk,
// which the Makefile includes).
//
// An `odin:` gate built every package without -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true,
// so a leak in pkg/http was a passing test there while `make test-http-odin` failed on
// it. Entries whose only signal is a leak had to run the whole four-package make target
// instead of their one test. Read rather than copied: a package added to the list would
// otherwise be leak-checked by its target and not by its mutation gates.

import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const LEAK_DEFINE = '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true';
export const LEAK_LIST = 'scripts/leak-checked.mk';

/**
 * The leak-checked package directories under `root`. A tree without the file (the
 * runner's fixture trees) has none; a file without the one line it exists for throws,
 * since reading it as "no package is leak-checked" would quietly drop the check.
 * @param {string} root
 * @returns {string[]}
 */
export function leakCheckedPackages(root) {
  const file = join(root, LEAK_LIST);
  if (!existsSync(file)) return [];
  const m = /^LEAK_CHECKED_PKGS\s*:=(.*)$/m.exec(readFileSync(file, 'utf8'));
  if (!m) throw new Error(`${LEAK_LIST} has no \`LEAK_CHECKED_PKGS := …\` line`);
  return m[1].split(/\s+/).filter((p) => p !== '');
}
