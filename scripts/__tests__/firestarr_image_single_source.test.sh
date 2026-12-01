#!/usr/bin/env bash
#
# The example config and the rehearsal config must name the SAME FireSTARR image,
# on the current registry path, pinned to a three-part version.
#
# WHY THIS EXISTS. Three places chose a FireSTARR image independently and all three
# disagreed, measured 2026-12-01:
#
#   .env.example:24            ghcr.io/cwfmf/firestarr/firestarr:0.9.20
#   rehearse-00-config.sh      ghcr.io/cwfmf/firestarr-cpp/firestarr:main-latest
#   the deployed demo          ghcr.io/cwfmf/firestarr-cpp/firestarr:main-latest
#
# So the rehearsal certified an image the example config told operators not to use,
# on a registry path #529 had already retired. A rehearsal that runs a different
# image from the one production will run certifies nothing about that release.
#
# WHAT MAKES THE RETIRED PATH DANGEROUS RATHER THAN MERELY UNTIDY. CWFMF COPIED the
# GHCR packages to `cwfmf/firestarr/firestarr` instead of moving them, so
# `cwfmf/firestarr-cpp/firestarr` still resolves and still answers `main-latest` --
# with the last build before the copy. #529 measured the two paths serving
# byte-identical manifests on 2026-11-10. They have since DIVERGED:
#
#   cwfmf/firestarr/firestarr      main-latest -> sha256:35a59b2218...
#   cwfmf/firestarr-cpp/firestarr  main-latest -> sha256:55f482925e...
#
# A puller on the retired path gets a frozen image wearing a moving tag's name, with
# no error at any point. firestarr_registry_current.test.sh owns that naming rule
# tree-wide; this file owns the narrower claim that these two files AGREE.
#
# AND THE TAG MUST NOT FLOAT. `main-latest` is not even the newest release build --
# measured 2026-12-01, `main-latest` resolved to sha256:35a59b2218 while the newest
# three-part tag 0.9.29 resolved to sha256:9d03c81dd303. A floating tag can move
# between the rehearsal and the release it is meant to certify, which is the one
# thing a rehearsal cannot tolerate.
#
# THE CHECKS ARE OFFLINE AND DELIBERATELY SO. They assert which image is NAMED and
# that the two names MATCH, never what the registry serves -- a suite that queried
# GHCR would fail air-gapped and in CI without credentials.
# firestarr_image_preflight.test.sh owns the live resolve check.
#
# Deps: bash 3.x (macOS ships 3.2), grep and sed only. Exit 0 = all pass, 1 = any fail.

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../.." && pwd)"
ENV_EXAMPLE="$REPO/.env.example"
REHEARSE_CONFIG="$REPO/Documentation/plans/rehearse-00-config.sh"

CURRENT_REPO_PATH="ghcr.io/cwfmf/firestarr/firestarr"

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "    ok   $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL   $1"; [ $# -gt 1 ] && echo "         $2"; }

[ -f "$ENV_EXAMPLE" ]      || { echo "not found: $ENV_EXAMPLE"; exit 1; }
[ -f "$REHEARSE_CONFIG" ]  || { echo "not found: $REHEARSE_CONFIG"; exit 1; }

# ---------------------------------------------------------------------------
# Extract what each file names.
#
# The example config's line is COMMENTED OUT on purpose -- the installer writes
# the real value -- so the optional leading `#` is part of the pattern, not an
# oversight. Anchoring on `FIRESTARR_IMAGE=` keeps this off NOMAD_APP_IMAGE and
# off the FIRESTARR_IMAGE_REPO/_TAG pair in the rehearsal script.
# ---------------------------------------------------------------------------
env_ref="$(grep -E "^[[:space:]]*#?[[:space:]]*FIRESTARR_IMAGE=" "$ENV_EXAMPLE" \
           | head -1 | sed 's/.*FIRESTARR_IMAGE=//' | tr -d '"'"'"' \r')"
env_repo="${env_ref%:*}"
env_tag="${env_ref##*:}"

reh_repo="$(grep -E '^[[:space:]]*:[[:space:]]*"\$\{FIRESTARR_IMAGE_REPO:=' "$REHEARSE_CONFIG" \
            | head -1 | sed 's/.*:=//; s/}".*//')"
reh_tag="$(grep -E '^[[:space:]]*:[[:space:]]*"\$\{FIRESTARR_IMAGE_TAG:=' "$REHEARSE_CONFIG" \
           | head -1 | sed 's/.*:=//; s/}".*//')"

# A blank extraction and a wrong value are byte-identical to every check below,
# so refuse to grade an empty measurement.
for pair in "env_ref:$env_ref" "reh_repo:$reh_repo" "reh_tag:$reh_tag"; do
  if [ -z "${pair#*:}" ]; then
    bad "extracted a value for ${pair%%:*}" "extraction returned empty -- the pattern no longer matches the file"
  else
    ok "extracted a value for ${pair%%:*} (${pair#*:})"
  fi
done

# ---------------------------------------------------------------------------
# Both files name the CURRENT registry path.
# ---------------------------------------------------------------------------
if [ "$env_repo" = "$CURRENT_REPO_PATH" ]; then
  ok "the example config names the current registry path"
else
  bad "the example config names the current registry path" \
      "got '$env_repo', want '$CURRENT_REPO_PATH'"
fi

if [ "$reh_repo" = "$CURRENT_REPO_PATH" ]; then
  ok "the rehearsal config names the current registry path"
else
  bad "the rehearsal config names the current registry path" \
      "got '$reh_repo', want '$CURRENT_REPO_PATH'"
fi

# ---------------------------------------------------------------------------
# Neither may use a floating tag.
# ---------------------------------------------------------------------------
for pair in "the example config:$env_tag" "the rehearsal config:$reh_tag"; do
  who="${pair%%:*}"; tag="${pair#*:}"
  case "$tag" in
    latest|*-latest|main|dev|unstable)
      bad "$who pins a non-floating tag" "'$tag' floats; it can move between the rehearsal and the release" ;;
    [0-9]*.[0-9]*.[0-9]*)
      case "$tag" in
        *.*.*.*) bad "$who pins a non-floating tag" "'$tag' is a four-part version; the repository uses three" ;;
        *)       ok  "$who pins a non-floating tag ($tag)" ;;
      esac ;;
    *)
      bad "$who pins a non-floating tag" "unrecognised tag shape: '$tag'" ;;
  esac
done

# ---------------------------------------------------------------------------
# THE POINT OF THE FILE: the two must agree, so the rehearsal runs the image
# production will run.
# ---------------------------------------------------------------------------
if [ "$env_repo:$env_tag" = "$reh_repo:$reh_tag" ]; then
  ok "the example config and the rehearsal config name the same image ($env_repo:$env_tag)"
else
  bad "the example config and the rehearsal config name the same image" \
      "example '$env_repo:$env_tag' vs rehearsal '$reh_repo:$reh_tag'"
fi

echo
echo "firestarr_image_single_source: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
