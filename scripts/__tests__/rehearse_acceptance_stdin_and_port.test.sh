#!/usr/bin/env bash
#
# Step 30's two defects, found by running it on box 4 on 2026-12-03.
#
# DEFECT A -- ssh ate the operator's consent.
#   Check 1 records a human's y/N answer with `IFS= read -r ANS`. But it first
#   calls RUN, and RUN is `$REHEARSE_SSH "$*"` with stdin left attached. ssh
#   consumes stdin, so the answer was swallowed before `read` ran and the script
#   recorded "operator did not confirm" on a box where the prompt was correct.
#   This is step-10 defect 2 with the sign reversed: there stdin had to be CLOSED
#   so an installer took its non-interactive path; here it must be PROTECTED so a
#   human's answer survives. Same resource, opposite requirement, and step 30 got
#   it wrong in the one place where consent is the thing being measured.
#
# DEFECT B -- the health check was aimed at our own constant.
#   rehearse-00-config.sh carried `HOSTPORT:=53000` and check 3 curled
#   127.0.0.1:53000. Measured on box 4: the container publishes 0.0.0.0:3901->3001,
#   `docker port nomad 3001` says 3901, .env says 3901, health on 3901 is HTTP 200,
#   and 53000 has no listening socket and no .env entry. 53000 is the DEMO's
#   mapping. So the check reported a healthy backend as down, under a line reading
#   "an exit-1 backend from a missing required key looks exactly like this" --
#   a false failure that sends an operator hunting a missing key on release night.
#   The remedy is not a different constant: the port must be DERIVED from the box
#   and the check must REFUSE when it cannot be, because a silent default here
#   gives the opposite of the truth rather than a vaguer version of it.
#
# HOW THIS TESTS DEFECT A, and why it is not a grep. A grep for "< /dev/null"
# would pass the moment the string appeared anywhere. Instead both variants of
# the script are RUN against a stub that devours stdin exactly as ssh does, and
# THE TWO RUNS ARE REQUIRED TO DISAGREE: the shipped script must record the
# answer, and a copy with the protection stripped must lose it. One run alone is
# satisfiable by accident -- a harness that never reaches check 1 reports "no
# prompt" and "answer recorded" as the same silence.
#
# Deps: bash 3.x, grep/sed/awk. Offline, no box, no docker. Exit 0 = all pass.

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLANS="$TEST_DIR/../../Documentation/plans"
STEP30="$PLANS/rehearse-30-acceptance.sh"
CONFIG="$PLANS/rehearse-00-config.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pass=0; fail=0
expect() { if [ "$2" -eq 0 ]; then echo "  ok   - $1"; pass=$((pass+1));
           else echo "  FAIL - $1"; fail=$((fail+1)); fi; }

for F in "$STEP30" "$CONFIG"; do
  [ -f "$F" ] || { echo "missing: $F"; exit 1; }
done

# A stub that behaves like ssh in the one way that matters: it reads all of
# stdin before answering. Anything it is asked, it answers "nomad-app", which is
# enough for check 1 to detect exactly one compose project.
cat > "$tmp/fakessh" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
echo "nomad-app"
STUB
chmod +x "$tmp/fakessh"

# -------------------------------------------------------------------------
# DEFECT A: run the real script and a stripped copy; require disagreement.
# -------------------------------------------------------------------------
echo "== defect A: the operator's answer must survive the ssh calls"

run_variant() { # $1 = dir holding the variant; echoes the check-1 verdict line
  printf 'y\n' | env REHEARSE_SSH="$tmp/fakessh" NOMAD_AUTH_MODE=simple \
    bash "$1/rehearse-30-acceptance.sh" 2>/dev/null \
    | grep -E '(PASS|FAIL|SKIP)[[:space:]]+check 1' | head -1
}

mkdir -p "$tmp/shipped" "$tmp/stripped"
cp "$STEP30" "$tmp/shipped/rehearse-30-acceptance.sh"
cp "$CONFIG" "$tmp/shipped/rehearse-00-config.sh"
# The stripped copy: remove any stdin protection from the RUN definition only.
sed -e '/^RUN() {/ s|[[:space:]]*<[[:space:]]*/dev/null||g' \
    -e '/^RUN() {/ s|\$REHEARSE_SSH -n |$REHEARSE_SSH |' \
    "$STEP30" > "$tmp/stripped/rehearse-30-acceptance.sh"
cp "$CONFIG" "$tmp/stripped/rehearse-00-config.sh"

SHIPPED_LINE="$(run_variant "$tmp/shipped")"
STRIPPED_LINE="$(run_variant "$tmp/stripped")"
echo "    shipped  : ${SHIPPED_LINE:-<no check 1 line at all>}"
echo "    stripped : ${STRIPPED_LINE:-<no check 1 line at all>}"

# CONTROL FIRST: the stripped copy must LOSE the answer. If it does not, the
# harness is not reproducing the defect and the shipped result proves nothing.
case "$STRIPPED_LINE" in
  *"FAIL"*) STRIPPED_LOST=0 ;;
  *)        STRIPPED_LOST=1 ;;
esac
expect "CONTROL: with stdin protection stripped, the answer is LOST (check 1 fails)" "$STRIPPED_LOST"

if [ "$STRIPPED_LOST" -ne 0 ]; then
  echo "  REFUSING TO REPORT A PASS on defect A: the control did not reproduce the"
  echo "  defect, so 'the answer survived' is unfalsifiable in this harness."
  echo ""
  echo "rehearse_acceptance_stdin_and_port: pass=$pass fail=$((fail+1))"
  exit 1
fi

case "$SHIPPED_LINE" in
  *"PASS"*) SHIPPED_KEPT=0 ;;
  *)        SHIPPED_KEPT=1 ;;
esac
expect "the shipped script RECORDS the piped answer (check 1 passes)" "$SHIPPED_KEPT"
expect "and the two runs DISAGREE, which is what makes either one meaningful" \
       "$([ "$SHIPPED_LINE" != "$STRIPPED_LINE" ] && echo 0 || echo 1)"

# -------------------------------------------------------------------------
# DEFECT B: the port is derived from the box, and absence refuses.
# -------------------------------------------------------------------------
echo "== defect B: the published host port is derived, never a constant"

HARD=$(grep -cE '^\s*:\s*"\$\{HOSTPORT:=[0-9]+\}"' "$CONFIG"); HARD=${HARD:-0}
expect "no numeric default is baked into HOSTPORT (hardcoded defaults found: $HARD)" \
       "$([ "$HARD" -eq 0 ] && echo 0 || echo 1)"
DEFINED=$(grep -c 'HOSTPORT' "$CONFIG"); DEFINED=${DEFINED:-0}
expect "CONTROL: HOSTPORT is still a knob an operator can override ($DEFINED mention(s))" \
       "$([ "$DEFINED" -ge 1 ] && echo 0 || echo 1)"

DERIVER=$(grep -c 'derive_host_port' "$CONFIG"); DERIVER=${DERIVER:-0}
expect "rehearse-00-config.sh defines derive_host_port ($DERIVER mention(s))" \
       "$([ "$DERIVER" -ge 1 ] && echo 0 || echo 1)"
USED=$(grep -c 'derive_host_port' "$STEP30"); USED=${USED:-0}
expect "check 3 USES it rather than defining its own ($USED mention(s) in step 30)" \
       "$([ "$USED" -ge 1 ] && echo 0 || echo 1)"

if [ "$DERIVER" -ge 1 ]; then
  # Behaviour: a mapping is parsed to its port; no mapping REFUSES.
  cat > "$tmp/port_yes" <<'S'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
echo "0.0.0.0:3901"
S
  cat > "$tmp/port_no" <<'S'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
S
  chmod +x "$tmp/port_yes" "$tmp/port_no"

  GOT=$(env REHEARSE_SSH="$tmp/port_yes" bash -c ". '$CONFIG' >/dev/null 2>&1; derive_host_port" 2>/dev/null | tr -d ' \r\n')
  expect "derive_host_port turns '0.0.0.0:3901' into 3901 (got '${GOT:-<empty>}')" \
         "$([ "$GOT" = "3901" ] && echo 0 || echo 1)"

  env REHEARSE_SSH="$tmp/port_no" bash -c ". '$CONFIG' >/dev/null 2>&1; derive_host_port" >"$tmp/noout" 2>/dev/null
  RC=$?
  NOOUT=$(tr -d ' \r\n' < "$tmp/noout")
  expect "with no mapping it REFUSES (rc=$RC, expect non-zero) rather than defaulting" \
         "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
  expect "and prints no port when it refuses (printed '${NOOUT:-<nothing>}')" \
         "$([ -z "$NOOUT" ] && echo 0 || echo 1)"
  # The sharpest one: a refusal must not quietly become the demo's port.
  expect "a refusal never yields 53000, the demo's mapping (printed '${NOOUT:-<nothing>}')" \
         "$([ "$NOOUT" != "53000" ] && echo 0 || echo 1)"
fi

echo ""
echo "rehearse_acceptance_stdin_and_port: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
