// Quarantine for manifest entries that are known to be flaky (scripts/run-mutations.mjs).
//
// Two entries survive intermittently on CI's 4 cores and never locally (#191), and
// that made both CI mutation jobs `continue-on-error` for the whole manifest: the
// other entries lost their power to block along with the two. A quarantined entry
// still runs and its verdict is still printed, tagged with its issue; only a
// non-kill of it stops counting as a failure of the run, and the summary counts those
// apart, so a reader sees how many there were.
//
// The field is `quarantine: "<issue ref> — <reason>"`. The issue reference is
// required: a quarantine with nothing tracking it is a deletion nobody has to answer
// for. A STALE quarantined entry still fails: a `find` that no longer matches is the
// manifest's rot, not the flakiness the quarantine names.

// `#191`, or an issue URL's `/issues/191`.
const ISSUE_REF = /(?:^|[^\w/])#(\d+)\b|\/issues\/(\d+)\b/;

/**
 * Why `value` is not a valid `quarantine` field, or null when it is.
 * @param {unknown} value
 * @returns {string|null}
 */
export function quarantineError(value) {
  if (typeof value !== 'string' || value.trim() === '') {
    return 'quarantine must be a non-empty string: "<issue ref> — <reason>"';
  }
  if (!ISSUE_REF.test(value)) {
    return `quarantine "${value}" names no issue (#N or an /issues/N URL) — a quarantine needs one tracking it`;
  }
  return null;
}

/** The issue a valid quarantine names, as `#N`. */
export function quarantineIssue(value) {
  const m = ISSUE_REF.exec(value);
  return `#${m[1] ?? m[2]}`;
}
