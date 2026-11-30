# The packages whose Odin tests fail on a leak or a bad free. core/testing only reports
# one unless ODIN_TEST_FAIL_ON_BAD_MEMORY is set (a #config, so -define, not an
# environment variable). Their own targets and `make test-one` (the Makefile, which
# includes this file) and every `odin:` gate of the mutation gate
# (scripts/lib/leak-checked.mjs) read this list, so a test run alone is held to what its
# package's target holds it to: test-one without it printed "+++ leak 64.00KiB" and then
# "The test was successful", rc 0.
#
# One line, `LEAK_CHECKED_PKGS := <dir> <dir> ...`: the mutation gate reads it as text.
LEAK_CHECKED_PKGS := pkg/html pkg/http pkg/http/cookie pkg/tls pkg/http/proxy
