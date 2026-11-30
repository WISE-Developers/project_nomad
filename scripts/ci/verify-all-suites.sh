#!/usr/bin/env bash
#
# The verdict behind the `All tests` required check: given the result of every
# suite job, decide whether the aggregate gate passes.
#
# This lives in a script rather than inline in tests.yml because an inline
# `run:` can only be checked by READING it, and this verdict is the difference
# between a mergeable PR and a blocked one. Here it is executed against real
# inputs by all_tests_not_published_by_duplicate_run.test.sh.
#
# THE SEMANTICS ARE DELIBERATELY UNCHANGED from the inline version: a result of
# `failure` or `cancelled` fails the gate. `cancelled` MUST keep failing -- a
# suite that never finished is not a suite that passed, and teaching this script
# to ignore cancellation is the one fix #580 was not allowed to take. #580's
# false red came from a superseded PUSH run publishing this check at all, and it
# is fixed at the trigger in tests.yml, not here.
#
# Usage: verify-all-suites.sh <result> [<result> ...]
# Exit 0 = every suite passed. Exit 1 = the gate fails.

set -u

if [ "$#" -eq 0 ]; then
    echo "No suite results were passed to the gate."
    echo "An absent measurement is not a pass: refusing rather than reporting green."
    exit 1
fi

failed=0
for result in "$@"; do
    case "$result" in
        failure|cancelled)
            echo "Suite result: $result"
            failed=1
            ;;
        *)
            echo "Suite result: $result"
            ;;
    esac
done

if [ "$failed" -eq 1 ]; then
    echo "One or more test jobs did not pass"
    exit 1
fi

echo "All test jobs passed"
