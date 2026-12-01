#!/usr/bin/env bash
#
# Every PR into main showed a RED required "All tests" check that no test
# produced (#580).
#
# THE MECHANISM, measured on PR #581 (head 819443f, merged 2026-11-25). One SHA
# carried FOUR workflow runs, because tests.yml fires on both `push` (every
# branch) and `pull_request`:
#
#   45645026149  Tests  event=push          conclusion=cancelled
#   45645196687  Tests  event=pull_request  conclusion=success
#
# The concurrency group matches across the pair, so the push run is cancelled
# mid-flight -- that part works and is #399's fix. But `all-tests` carries
# `if: always()`, so it RUNS INSIDE THE CANCELLED RUN, sees its needs as
# `cancelled`, and exits 1. That publishes a check named "All tests" with
# conclusion=failure (id 139314367437) beside the real green one from the PR run
# (id 139315948749).
#
# "All tests" is a REQUIRED context on main, so the corpse of a superseded run
# sits on the PR as a red required check. No suite failed.
#
# THE FIX IS AT THE TRIGGER, NOT AT THE GATE. The gate must keep failing on a
# cancelled suite: a run cancelled for any other reason is NOT a pass, and
# teaching the gate to ignore `cancelled` would report green for a suite that
# never finished. Instead the aggregator stops publishing the required check
# from push runs altogether -- those are the runs that get superseded -- while
# pull_request runs, which are the ones branch protection actually reads, still
# publish it.
#
# WHY THE VERDICT LIVES IN A SCRIPT: a job-level `if:` and an inline `run:` can
# only be checked by READING them, and this decision is the difference between
# a mergeable PR and a blocked one. So the verdict is executed here against real
# inputs, following the precedent in stable_release_gate.test.sh.
#
# Deps: bash 3.x (macOS default), awk. Exit 0 = pass, 1 = fail.

set -u

cd "$(dirname "$0")/../.." || exit 1

WF=.github/workflows/tests.yml
VERIFY=scripts/ci/verify-all-suites.sh
fails=0

good() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; fails=$((fails+1)); }

[ -f "$WF" ] || { printf 'missing %s\n' "$WF"; exit 1; }

# The `all-tests` job block: from its key to the next top-level job key.
block="$(awk '/^  all-tests:/{f=1} f{print} f && /^  [a-z0-9_-]+:/ && !/^  all-tests:/{exit}' "$WF")"
[ -n "$block" ] || { printf 'could not locate the all-tests job in %s\n' "$WF"; exit 1; }

ifline="$(printf '%s\n' "$block" | awk -F'if:' '/^    if:/{print $2; exit}' | sed 's/^ *//')"

# ---------------------------------------------------------------------------
# 1. THE DEFECT. The aggregator must not publish the required check from a
#    `push` run. Those are the runs concurrency cancels, and a cancelled run is
#    where the false red is manufactured.
# ---------------------------------------------------------------------------
if printf '%s' "$ifline" | grep -q "event_name" && printf '%s' "$ifline" | grep -q "'push'"; then
  good "all-tests is gated on the event, so a push run does not publish the required check"
else
  bad "all-tests is gated on the event, so a push run does not publish the required check" \
      "its if: is [${ifline}] -- nothing here excludes event_name == 'push'"
fi

# ---------------------------------------------------------------------------
# 2. ITS CONTROL. Gating on the event must not cost us the check on the runs
#    branch protection actually reads. `always()` must survive too, or a failed
#    need would SKIP the aggregator and the required check would never report.
# ---------------------------------------------------------------------------
if printf '%s' "$ifline" | grep -q 'always()'; then
  good "all-tests still carries always(), so a failed suite still reaches the gate"
else
  bad "all-tests still carries always(), so a failed suite still reaches the gate" \
      "its if: is [${ifline}]"
fi

# ---------------------------------------------------------------------------
# 2b. THE REMAINING HALF OF #580, AND THE GUARD ABOVE CANNOT COVER IT.
#
#     A job-level `if:` is evaluated only once `needs:` resolve. When the run is
#     CANCELLED mid-flight the aggregator is killed while still queued, so the
#     condition never runs and GitHub publishes a check named `All tests`
#     anyway -- conclusion `cancelled` rather than `failure`, which is a
#     different colour of the same block. Measured on dev push 0e6fe2a, run
#     46506369522.
#
#     So the cancellation itself has to stop happening. Keyed by BRANCH, the
#     bot's push to dev and the dev->main PR shared `tests-dev` and killed each
#     other. Keyed by SHA with cancel-in-progress OFF, runs for one commit queue
#     instead of cancelling, and runs for different commits no longer collide
#     at all.
#
#     THE COST, STATED SO IT IS NOT REDISCOVERED AS A BUG: this deliberately
#     reverses #399's cancellation. Both the push and the pull_request run for a
#     SHA now execute every suite, one after the other, and a superseding push
#     no longer kills the older commit's run. More CI minutes, bought for a
#     required check that cannot be poisoned by a corpse.
# ---------------------------------------------------------------------------
cgroup="$(awk '/^concurrency:/{f=1} f && /^  group:/{sub(/^  group: */,""); print; exit}' "$WF")"
ccancel="$(awk '/^concurrency:/{f=1} f && /^  cancel-in-progress:/{sub(/^  cancel-in-progress: */,""); print; exit}' "$WF")"

if printf '%s' "$cgroup" | grep -q 'sha'; then
  good "the concurrency group is keyed by SHA, so push and pull_request for one commit share a group"
else
  bad "the concurrency group is keyed by SHA, so push and pull_request for one commit share a group" \
      "group is [${cgroup}] -- a branch key puts two different commits in one group and makes them cancel each other"
fi

if [ "$ccancel" = "false" ]; then
  good "cancel-in-progress is off, so a queued run never becomes a cancelled 'All tests'"
else
  bad "cancel-in-progress is off, so a queued run never becomes a cancelled 'All tests'" \
      "cancel-in-progress is [${ccancel}] -- with it on, the two runs for one SHA still kill each other and publish the same cancelled check"
fi

if printf '%s' "$cgroup" | grep -q 'head_ref\|ref_name'; then
  bad "the concurrency group no longer keys on a branch name" \
      "group is [${cgroup}] -- it still contains a branch reference"
else
  good "the concurrency group no longer keys on a branch name"
fi

# ---------------------------------------------------------------------------
# 3. The verdict is executable rather than only readable.
# ---------------------------------------------------------------------------
if [ -x "$VERIFY" ]; then
  good "the suite verdict is an executable script, so the cases below are run and not read"
else
  bad "the suite verdict is an executable script, so the cases below are run and not read" \
      "expected an executable $VERIFY"
fi

# ---------------------------------------------------------------------------
# 4. CONTROL -- A GENUINE FAILURE STILL TURNS THE CHECK RED. This is the case
#    the fix must not weaken, and it is asserted as an EXECUTION, not a read.
# ---------------------------------------------------------------------------
if [ -x "$VERIFY" ]; then
  if "$VERIFY" success success failure success >/dev/null 2>&1; then
    bad "a genuine suite FAILURE still fails the gate" "verify exited 0 on a failure result"
  else
    good "a genuine suite FAILURE still fails the gate"
  fi

  # 5. THE FORBIDDEN FIX, ASSERTED AS AN ABSENCE. Making the gate ignore
  #    'cancelled' would have made #580 disappear and would green a suite that
  #    never finished. If someone takes that shortcut later, this goes red.
  if "$VERIFY" success cancelled success >/dev/null 2>&1; then
    bad "a CANCELLED suite still fails the gate" \
        "verify exited 0 on a cancelled result -- the gate was taught to ignore cancellation, which is the fix #580 must NOT take"
  else
    good "a CANCELLED suite still fails the gate (the gate was not taught to ignore cancellation)"
  fi

  # 6. ITS CONTROL. Without this the two cases above are satisfied by a script
  #    that fails unconditionally.
  if "$VERIFY" success success success >/dev/null 2>&1; then
    good "an all-success suite PASSES the gate (so the two cases above discriminate)"
  else
    bad "an all-success suite PASSES the gate (so the two cases above discriminate)" \
        "verify exited non-zero with every result success -- it cannot pass at all"
  fi

  # 7. An empty argument list is a FAILED MEASUREMENT, not a pass. A run whose
  #    needs produced nothing must not read as green.
  if "$VERIFY" >/dev/null 2>&1; then
    bad "no results at all fails the gate" "verify exited 0 with no results -- an absent measurement read as a pass"
  else
    good "no results at all fails the gate"
  fi
else
  bad "cases 4-7 could not run" "$VERIFY is missing, so the controls were not executed"
fi

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'all cases passed\n'; exit 0
fi
printf '%d case(s) failed\n' "$fails"; exit 1
