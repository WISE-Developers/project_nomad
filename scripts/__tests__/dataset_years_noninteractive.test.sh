#!/usr/bin/env bash
#
# The dataset installer's non-interactive path, and the rehearsal's agreement
# with it.
#
# WHY THIS EXISTS. Rehearsal step 20 called the dataset installer like this:
#
#     ./scripts/install-firestarr-dataset.sh --years '2026'
#
# install-firestarr-dataset.sh has NO argument parsing of any kind -- no
# getopts, no `case "$1"`, no `shift`. So `--years` was a flag that does
# nothing, the installer reached its year prompt with no tty, and the step died
# at "Enter year(s) to install" after step 10 had already spent ~25 minutes
# building and deploying on a live box. Measured 2026-12-03 on box 4.
#
# This is the THIRD time this shape has cost a box. Step 10 carried
# `--non-interactive`, also parsed by nothing, and step 10 named the version
# variable `NOMAD_VERSION` where the installer reads `VERSION`. Every one of the
# three was a real mechanism that exists under a different name:
#
#   FIRESTARR_DATASET_YEARS   suppresses the year prompt      (run_year_picker)
#   FIRESTARR_DOWNLOAD_DIR    suppresses the folder prompt     (install flow)
#
# SO THIS TEST ASSERTS TWO DIFFERENT THINGS, and it needs both:
#
#   1. BEHAVIOUR -- that the override actually suppresses the prompt and selects
#      the year. Run against the installer's real function with `read` stubbed.
#   2. AGREEMENT -- that step 20 passes those names through the ENVIRONMENT and
#      passes no `--flag` to a script that parses none.
#
# Check 1 alone would pass while step 20 stayed broken. Check 2 alone would pass
# if the installer renamed its variables. The defect lived in the gap.
#
# THE POSITIVE CONTROL IS NOT OPTIONAL. A harness that sources an extracted
# function can fail to reach the code at all, and then "read was never called"
# is true for the wrong reason -- a stub that is never exercised looks exactly
# like a prompt that was correctly suppressed. On 2026-12-02 three runs of a
# probe failed identically for that reason and both negative controls proved
# nothing. So the unset case must SEE the prompt, or this file reports its own
# harness as broken rather than reporting a pass.
#
# Deps: bash 3.x (macOS ships 3.2), grep/sed/awk only. Offline. Exit 0 = pass.

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER="$TEST_DIR/../install-firestarr-dataset.sh"
STEP20="$TEST_DIR/../../Documentation/plans/rehearse-20-firestarr-dataset.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pass=0; fail=0
expect() { # desc, condition-exit-code
  if [ "$2" -eq 0 ]; then echo "  ok   - $1"; pass=$((pass+1))
  else echo "  FAIL - $1"; fail=$((fail+1)); fi
}

[ -f "$INSTALLER" ] || { echo "installer not found at $INSTALLER"; exit 1; }
[ -f "$STEP20" ]    || { echo "step 20 not found at $STEP20"; exit 1; }

# ---------------------------------------------------------------------------
# 1. BEHAVIOUR: the real run_year_picker, with read and the network stubbed.
# ---------------------------------------------------------------------------
echo "== behaviour: run_year_picker honours FIRESTARR_DATASET_YEARS"

sed -n '/^run_year_picker() {/,/^}/p' "$INSTALLER" > "$tmp/fn.sh"
# A function body of a handful of lines means the extraction missed -- that is
# the "sourced an extracted block" trap, so refuse rather than test nothing.
FNLINES=$(wc -l < "$tmp/fn.sh" | tr -d ' ')
expect "run_year_picker extracted from the installer ($FNLINES lines, expect > 40)" \
       "$([ "$FNLINES" -gt 40 ] && echo 0 || echo 1)"

cat > "$tmp/harness.sh" <<EOF
set -u
RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; NC=""
print_step(){ :; }; print_success(){ :; }; print_warning(){ :; }
print_error(){ echo "ERR: \$1" >> "$tmp/errors"; }; print_info(){ :; }
ensure_unzip(){ return 0; }
is_url(){ return 0; }
fetch_index(){ echo '{"baseUrl":"https://example.invalid/d/","default":"2026"}'; }
json_scalar(){ case "\$2" in baseUrl) echo "https://example.invalid/d/";; default) echo 2026;; esac; }
# year <tab> file <tab> sha <tab> bytes
parse_datasets(){ printf '2025\tF_2025.zip\tdeadbeef\t3040290669\n2026\tF_2026.zip\tcafebabe\t3011111111\n'; }
bytes_for_years(){ echo 0; }          # 0 skips the disk-space block entirely
have_free_space(){ return 0; }
format_bytes(){ echo "\$1 bytes"; }
sha256_of(){ case "\$1" in *2026*) echo cafebabe;; *2025*) echo deadbeef;; *) echo NOPE;; esac; }
download_file(){ : > "\$2"; return 0; }
install_one_year(){ echo "\$2" >> "$tmp/installed"; }
read() { echo "PROMPTED" >> "$tmp/read_calls"; REPLY=""; return 0; }
FIRESTARR_DATASET_INDEX="https://example.invalid/d/index.json"
FIRESTARR_DATASET_PATH="$tmp/data"
FIRESTARR_DOWNLOAD_DIR="$tmp/dl"
. "$tmp/fn.sh"
EOF

run_picker() { # $1 = value for FIRESTARR_DATASET_YEARS ("" means unset)
  rm -f "$tmp/read_calls" "$tmp/installed" "$tmp/errors"
  : > "$tmp/read_calls"; : > "$tmp/installed"
  rm -rf "$tmp/data" "$tmp/dl"
  if [ -n "$1" ]; then
    FIRESTARR_DATASET_YEARS="$1" bash -c ". '$tmp/harness.sh'; run_year_picker" >/dev/null 2>&1
  else
    FIRESTARR_DATASET_YEARS="" bash -c ". '$tmp/harness.sh'; run_year_picker" >/dev/null 2>&1
  fi
}

# POSITIVE CONTROL FIRST. Unset: the prompt MUST be reached. If it is not, the
# harness never got to the selection and every other result here is void.
run_picker ""
CTRL_PROMPTS=$(grep -c PROMPTED "$tmp/read_calls" 2>/dev/null); CTRL_PROMPTS=${CTRL_PROMPTS:-0}
expect "CONTROL: with the override unset, the year prompt IS reached ($CTRL_PROMPTS read call(s), expect >= 1)" \
       "$([ "$CTRL_PROMPTS" -ge 1 ] && echo 0 || echo 1)"

if [ "$CTRL_PROMPTS" -lt 1 ]; then
  echo "  REFUSING TO REPORT A PASS: the control did not reach the prompt, so a"
  echo "  suppressed prompt and an unexercised stub are indistinguishable here."
  echo ""
  echo "dataset_years_noninteractive: pass=$pass fail=$((fail+1))"
  exit 1
fi

# Now the assertion itself.
run_picker "2026"
SET_PROMPTS=$(grep -c PROMPTED "$tmp/read_calls" 2>/dev/null); SET_PROMPTS=${SET_PROMPTS:-0}
INSTALLED=$(tr -d ' \n' < "$tmp/installed" 2>/dev/null)
expect "with FIRESTARR_DATASET_YEARS=2026 the prompt is NOT reached ($SET_PROMPTS read calls)" \
       "$([ "$SET_PROMPTS" -eq 0 ] && echo 0 || echo 1)"
expect "and the year actually selected is 2026 (install_one_year saw '$INSTALLED')" \
       "$([ "$INSTALLED" = "2026" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 2. AGREEMENT: step 20 must use those names, and must not pass flags.
# ---------------------------------------------------------------------------
echo "== agreement: rehearse-20 drives the installer the way the installer works"

# Control for this half: prove the installer really has no argv parsing, so the
# no-flags rule below is pointed at a fact rather than at a style preference.
ARGV_HITS=$(grep -cE 'getopts|^[[:space:]]*shift|case[[:space:]]+"?\$\{?1' "$INSTALLER" 2>/dev/null); ARGV_HITS=${ARGV_HITS:-0}
expect "CONTROL: the installer parses no arguments (argv constructs found: $ARGV_HITS, expect 0)" \
       "$([ "$ARGV_HITS" -eq 0 ] && echo 0 || echo 1)"

INVOKE=$(grep -n 'install-firestarr-dataset.sh' "$STEP20" | grep -v '^\s*#' | grep -vi 'would run' || true)
expect "step 20 invokes the dataset installer at all" \
       "$([ -n "$INVOKE" ] && echo 0 || echo 1)"

FLAGGED=$(printf '%s\n' "$INVOKE" | grep -c -- 'install-firestarr-dataset\.sh[^|&;]*--'); FLAGGED=${FLAGGED:-0}
expect "step 20 passes NO -- flag to a script that parses none (offending lines: $FLAGGED)" \
       "$([ "$FLAGGED" -eq 0 ] && echo 0 || echo 1)"

for VAR in FIRESTARR_DATASET_YEARS FIRESTARR_DOWNLOAD_DIR; do
  # The name must appear in step 20 AND be honoured by the installer. Either
  # alone is the gap the defect lived in.
  IN_STEP=$(grep -c "$VAR" "$STEP20"); IN_STEP=${IN_STEP:-0}
  IN_INST=$(grep -c "$VAR" "$INSTALLER"); IN_INST=${IN_INST:-0}
  expect "$VAR is set by step 20 ($IN_STEP) and read by the installer ($IN_INST)" \
         "$([ "$IN_STEP" -ge 1 ] && [ "$IN_INST" -ge 1 ] && echo 0 || echo 1)"
done

echo ""
echo "dataset_years_noninteractive: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
