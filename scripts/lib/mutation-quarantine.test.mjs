// The quarantine field's rule (scripts/lib/mutation-quarantine.mjs), in-process. What
// the runner does with a quarantined entry is run-mutations.test.mjs's.

import test from 'node:test';
import assert from 'node:assert/strict';
import { quarantineError, quarantineIssue } from './mutation-quarantine.mjs';

test('a quarantine names its issue as #N or an /issues/N URL', () => {
  for (const [value, issue] of [
    ['#191 — flaky on 4 cores', '#191'],
    ['flaky, see #12', '#12'],
    ['https://github.com/x-ror/larva/issues/191 — flaky', '#191'],
  ]) {
    assert.equal(quarantineError(value), null, `${value} was refused`);
    assert.equal(quarantineIssue(value), issue);
  }
});

test('a quarantine with no issue, or not a string, is refused', () => {
  for (const value of ['', '   ', 'flaky on CI', 'see 191', 'a#191', 'pr/191', 42, null]) {
    assert.notEqual(quarantineError(value), null, `${JSON.stringify(value)} was accepted`);
  }
});
