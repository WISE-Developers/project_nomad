#!/usr/bin/env bash
#
# ONE FireSTARR image, named in one place, and every consumer must agree with it.
#
# WHY THIS EXISTS. Five places chose a FireSTARR image independently and they
# disagreed, measured 2026-12-01:
#
#   .env.example:24                 ghcr.io/cwfmf/firestarr/firestarr:0.9.20
#   rehearse-00-config.sh           cwfmf/firestarr-cpp/firestarr:main-latest
#   the three installers            current path, tag defaulted to main-latest
#   FIRESTARR_REQUIREMENTS.md       current path, main-latest, both architectures
#   agency-raster-preparation.md    retired path, tag v0.9.7 -- never published
#
# So a rehearsal certified one image, a fresh install got another, and the
# operator-facing table documented a third. A rehearsal that runs a different
# image from the one production will run certifies nothing about that release.
#
# scripts/firestarr-image.pin IS THE SINGLE SOURCE. The installers read it at run
# time and refuse if it is missing; the documents and the two config files are
# checked against it here. A bump in one place without the others turns this red,
# which is the point: the failure list is the checklist.
#
# THE TAG MUST NOT FLOAT. `main-latest` follows the tip of CWFMF's `main`, so two
# installs on different days get different builds with no record of either. It is
# not even the newest release build -- measured 2026-12-01 on the current path,
# `main-latest` resolved to sha256:35a59b2218... while 0.9.29 resolved to
# sha256:9d03c81dd303....
#
# WHY THE INSTALLERS STILL CARRY A LITERAL REGISTRY ASSIGNMENT, and it is a real
# constraint rather than an oversight: firestarr_registry_current.test.sh
# discovers installers BY the pattern `FIRESTARR_REGISTRY=` and then greps a
# ghcr.io path out of that assignment. Replacing the literal with a pin lookup
# makes that path invisible to it, dropping its discovery count and blinding the
# tree-wide naming rule from #529. So the path stays a literal in each installer
# and is asserted EQUAL to the pin below; only the TAG is read from the pin, which
# is where the `${...:-main-latest}` fallback lived.
#
# THE CHECKS ARE OFFLINE AND DELIBERATELY SO -- they assert which image is NAMED
# and that every name MATCHES, never what the registry serves. A suite that
# queried GHCR would fail air-gapped and in CI without credentials.
# firestarr_image_preflight.test.sh owns the live resolve check.
#
# Deps: bash 3.x (macOS ships 3.2), grep and sed only. Exit 0 = all pass.

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../.." && pwd)"

PIN="$REPO/scripts/firestarr-image.pin"
ENV_EXAMPLE="$REPO/.env.example"
REHEARSE_CONFIG="$REPO/Documentation/plans/rehearse-00-config.sh"
REQUIREMENTS="$REPO/FIRESTARR_REQUIREMENTS.md"
AGENCY_DOC="$REPO/Documentation/Nomad/agency-raster-preparation.md"

INSTALLERS="install-nomad-headless.sh install_nomad_setup.sh install-nomad-demo.sh"

# Installers that CANNOT read the pin at run time, because they are documented as
# `curl ... | bash` in Documentation/Nomad/deterministic-installers.md and so have no
# sibling file. They carry the pinned values as LITERALS and are asserted equal to the
# pin here. Fetching the pin over the network at install time was rejected: it makes
# the installer depend on a second remote at the worst moment, and a 404 there is
# indistinguishable from an empty value.
LITERAL_IMAGE_INSTALLERS="install-nomad-san-docker.sh"

# Installers that read the binary release tag from the pin (repository checkouts).
BINARY_PIN_READERS="install-nomad-headless.sh install_nomad_setup.sh"

# Installers that carry the binary release tag as a literal, for the curl reason above.
BINARY_LITERAL_INSTALLERS="install-nomad-san-metal.sh"

CURRENT_REPO_PATH="ghcr.io/cwfmf/firestarr/firestarr"
RETIRED_FRAGMENT="firestarr-cpp"

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "    ok   $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL   $1"; [ $# -gt 1 ] && echo "         $2"; }

for f in "$PIN" "$ENV_EXAMPLE" "$REHEARSE_CONFIG" "$REQUIREMENTS" "$AGENCY_DOC"; do
  [ -f "$f" ] || { echo "not found: $f"; exit 1; }
done

pin_value() {
  grep -E "^$1=" "$PIN" | head -1 | sed "s/^$1=//" | tr -d '"'"'"' \r'
}

# ---------------------------------------------------------------------------
# THE PIN ITSELF. Every assertion below compares against these, so a blank
# extraction here would make the whole file agree with nothing and pass.
# ---------------------------------------------------------------------------
pin_repo="$(pin_value FIRESTARR_IMAGE_REPO)"
pin_tag="$(pin_value FIRESTARR_IMAGE_TAG)"
pin_digest="$(pin_value FIRESTARR_IMAGE_DIGEST)"

for pair in "FIRESTARR_IMAGE_REPO:$pin_repo" "FIRESTARR_IMAGE_TAG:$pin_tag" "FIRESTARR_IMAGE_DIGEST:$pin_digest"; do
  key="${pair%%:*}"; val="${pair#*:}"
  if [ -n "$val" ]; then
    ok "the pin defines $key ($val)"
  else
    bad "the pin defines $key" "extraction returned empty -- the pin's format changed and every comparison below is now vacuous"
  fi
done
[ -n "$pin_repo" ] && [ -n "$pin_tag" ] || { echo; echo "firestarr_image_single_source: $pass passed, $fail failed"; exit 1; }

pin_ref="$pin_repo:$pin_tag"

if [ "$pin_repo" = "$CURRENT_REPO_PATH" ]; then
  ok "the pin names the current registry path"
else
  bad "the pin names the current registry path" "got '$pin_repo', want '$CURRENT_REPO_PATH'"
fi

case "$pin_tag" in
  latest|*-latest|main|dev|unstable)
    bad "the pin's tag does not float" "'$pin_tag' follows a branch; two installs on different days get different builds" ;;
  [0-9]*.[0-9]*.[0-9]*)
    case "$pin_tag" in
      *.*.*.*) bad "the pin's tag does not float" "'$pin_tag' is a four-part version; this repository uses three" ;;
      *)       ok  "the pin's tag does not float and uses the three-part scheme ($pin_tag)" ;;
    esac ;;
  *) bad "the pin's tag does not float" "unrecognised tag shape: '$pin_tag'" ;;
esac

case "$pin_digest" in
  sha256:*) ok "the pin records a sha256 digest" ;;
  *)        bad "the pin records a sha256 digest" "got '$pin_digest'" ;;
esac

# ---------------------------------------------------------------------------
# THE BINARY RELEASE TAG. The metal installers download a GitHub release asset
# rather than pulling an image, so it is a second value that must not float.
#
# THE `v` PREFIX ASYMMETRY IS THE TRAP HERE, and it is not cosmetic: the GIT TAG
# carries a `v` (`v0.9.29`) while the IMAGE TAG does not (`0.9.29`). The same
# version therefore has two spellings depending on which artefact you are naming,
# and waiting on the wrong one waits forever -- its 404 is indistinguishable from
# "not published yet". env_firestarr_image.test.sh forbids a `v` on IMAGE
# references for exactly this reason; this check requires one on the RELEASE tag.
# ---------------------------------------------------------------------------
pin_binary_tag="$(pin_value FIRESTARR_BINARY_RELEASE_TAG)"
if [ -z "$pin_binary_tag" ]; then
  bad "the pin defines FIRESTARR_BINARY_RELEASE_TAG" \
      "the metal installers download a release asset and have no pinned tag to use"
else
  ok "the pin defines FIRESTARR_BINARY_RELEASE_TAG ($pin_binary_tag)"

  case "$pin_binary_tag" in
    *-latest|main|dev|unstable)
      bad "the pin's binary release tag does not float" \
          "'$pin_binary_tag' moves; and unstable-latest carried ZERO assets when measured 2026-12-01, so the download 404s" ;;
    v[0-9]*.[0-9]*.[0-9]*)
      case "$pin_binary_tag" in
        *.*.*.*) bad "the pin's binary release tag does not float" "'$pin_binary_tag' is a four-part version" ;;
        *)       ok  "the pin's binary release tag does not float and carries the git tag's v prefix ($pin_binary_tag)" ;;
      esac ;;
    [0-9]*)
      bad "the pin's binary release tag does not float" \
          "'$pin_binary_tag' has no v prefix; the GIT tag carries one even though the image tag does not" ;;
    *)
      bad "the pin's binary release tag does not float" "unrecognised shape: '$pin_binary_tag'" ;;
  esac

  # The two artefacts must describe the SAME version, allowing for the v prefix.
  # A binary one release behind the engine image is the kind of skew that produces
  # a working install and wrong results, which is worse than a failed install.
  if [ "${pin_binary_tag#v}" = "$pin_tag" ]; then
    ok "the binary release tag and the image tag are the same version (${pin_binary_tag#v})"
  else
    bad "the binary release tag and the image tag are the same version" \
        "binary '${pin_binary_tag#v}' vs image '$pin_tag'"
  fi
fi

# ---------------------------------------------------------------------------
# CONSUMER 1: the example config. Its line is COMMENTED OUT on purpose -- the
# installer writes the real value -- so the optional leading `#` is part of the
# pattern. Anchoring on `FIRESTARR_IMAGE=` keeps this off NOMAD_APP_IMAGE.
# ---------------------------------------------------------------------------
env_ref="$(grep -E "^[[:space:]]*#?[[:space:]]*FIRESTARR_IMAGE=" "$ENV_EXAMPLE" \
           | head -1 | sed 's/.*FIRESTARR_IMAGE=//' | tr -d '"'"'"' \r')"
if [ -z "$env_ref" ]; then
  bad "the example config names a FireSTARR image" "extraction returned empty -- the pattern no longer matches the file"
elif [ "$env_ref" = "$pin_ref" ]; then
  ok "the example config matches the pin ($env_ref)"
else
  bad "the example config matches the pin" "example '$env_ref' vs pin '$pin_ref'"
fi

# ---------------------------------------------------------------------------
# CONSUMER 2: the rehearsal config, including the expected digest. A rehearsal
# on a different image from the pinned one certifies the wrong artefact.
# ---------------------------------------------------------------------------
reh_repo="$(grep -E '^[[:space:]]*:[[:space:]]*"\$\{FIRESTARR_IMAGE_REPO:=' "$REHEARSE_CONFIG" | head -1 | sed 's/.*:=//; s/}".*//')"
reh_tag="$(grep -E '^[[:space:]]*:[[:space:]]*"\$\{FIRESTARR_IMAGE_TAG:=' "$REHEARSE_CONFIG" | head -1 | sed 's/.*:=//; s/}".*//')"
reh_digest="$(grep -E '^[[:space:]]*:[[:space:]]*"\$\{FIRESTARR_DIGEST_EXPECTED:=' "$REHEARSE_CONFIG" | head -1 | sed 's/.*:=//; s/}".*//')"

# Compared one at a time rather than packed into a delimited string: a digest
# CONTAINS a colon, so a `field:got:want` loop split it mid-value and reported
# 'sha256' against the whole digest. The first version of this check failed for
# that reason and not because the files disagreed -- a test that is wrong in the
# same direction as the code it guards is the one that gets believed.
check_matches_pin() {
  # $1 = what, $2 = got, $3 = want
  if [ -z "$2" ]; then
    bad "the rehearsal config's $1 matches the pin" "extraction returned empty -- the pattern no longer matches the file"
  elif [ "$2" = "$3" ]; then
    ok "the rehearsal config's $1 matches the pin ($2)"
  else
    bad "the rehearsal config's $1 matches the pin" "rehearsal '$2' vs pin '$3'"
  fi
}
check_matches_pin repo   "$reh_repo"   "$pin_repo"
check_matches_pin tag    "$reh_tag"    "$pin_tag"
check_matches_pin digest "$reh_digest" "$pin_digest"

# ---------------------------------------------------------------------------
# CONSUMER 3: the three installers.
#
# Three separate claims per installer, and the third is the one that was broken:
#   a. it READS the pin, so the tag is not its own to choose
#   b. it carries NO `${FIRESTARR_IMAGE_TAG...:-...}` fallback -- a silent default
#      is what shipped main-latest to every fresh install
#   c. its literal registry assignment composes to the pin's path
# ---------------------------------------------------------------------------
for n in $INSTALLERS; do
  f="$REPO/scripts/$n"
  if [ ! -f "$f" ]; then
    bad "$n exists" "not found at $f"
    continue
  fi

  if grep -q 'firestarr-image\.pin' "$f"; then
    ok "$n reads the image pin"
  else
    bad "$n reads the image pin" "no reference to firestarr-image.pin -- it is choosing an image of its own"
  fi

  fallback="$(grep -nE 'FIRESTARR_IMAGE_TAG[A-Z0-9_]*=.*:-' "$f" || true)"
  if [ -z "$fallback" ]; then
    ok "$n has no defaulted FireSTARR tag"
  else
    bad "$n has no defaulted FireSTARR tag" \
        "$(echo "$fallback" | head -2 | tr '\n' ' ')"
  fi

  floating="$(grep -nE "firestarr[A-Za-z0-9./-]*:(main|dev|unstable)-latest" "$f" | grep -v '^[0-9]*:#' || true)"
  if [ -z "$floating" ]; then
    ok "$n names no floating FireSTARR tag outside comments"
  else
    bad "$n names no floating FireSTARR tag outside comments" \
        "$(echo "$floating" | head -2 | tr '\n' ' ')"
  fi

  reg="$(grep -E '^FIRESTARR_REGISTRY=' "$f" | head -1 | cut -d'"' -f2)"
  nam="$(grep -E '^FIRESTARR_IMAGE_NAME=' "$f" | head -1 | cut -d'"' -f2)"
  if [ -z "$reg" ] || [ -z "$nam" ]; then
    bad "$n composes the pin's registry path" "extraction returned empty (registry='$reg' name='$nam')"
  elif [ "$reg/$nam" = "$pin_repo" ]; then
    ok "$n composes the pin's registry path ($reg/$nam)"
  else
    bad "$n composes the pin's registry path" "got '$reg/$nam', pin says '$pin_repo'"
  fi
done

# ---------------------------------------------------------------------------
# CONSUMER 3b: the curl-piped image installer, which carries LITERALS.
#
# install-nomad-san-docker.sh is run as `curl ... | bash`, so there is no sibling
# pin for it to read and no safe way to read one -- fetching the pin over the
# network would add a second remote dependency at install time, and a 404 there
# reads exactly like an empty value. It therefore writes the pinned values in
# directly, and this check is what keeps them from drifting: the literals must
# equal the pin, and none of the four may be behind a `${VAR:-default}`.
# ---------------------------------------------------------------------------
for n in $LITERAL_IMAGE_INSTALLERS; do
  f="$REPO/scripts/$n"
  if [ ! -f "$f" ]; then
    bad "$n exists" "not found at $f"
    continue
  fi

  defaults="$(grep -nE '^(FIRESTARR_REGISTRY|FIRESTARR_IMAGE_NAME|FIRESTARR_IMAGE_TAG|FIRESTARR_IMAGE_TAG_ARM64)=.*:-' "$f" || true)"
  if [ -z "$defaults" ]; then
    ok "$n has no defaulted FireSTARR image value"
  else
    bad "$n has no defaulted FireSTARR image value" \
        "$(echo "$defaults" | head -4 | tr '\n' ' ')"
  fi

  l_reg="$(grep -E '^FIRESTARR_REGISTRY=' "$f" | head -1 | cut -d'"' -f2)"
  l_nam="$(grep -E '^FIRESTARR_IMAGE_NAME=' "$f" | head -1 | cut -d'"' -f2)"
  l_tag="$(grep -E '^FIRESTARR_IMAGE_TAG=' "$f" | head -1 | cut -d'"' -f2)"
  l_arm="$(grep -E '^FIRESTARR_IMAGE_TAG_ARM64=' "$f" | head -1 | cut -d'"' -f2)"

  if [ -z "$l_reg" ] || [ -z "$l_nam" ] || [ -z "$l_tag" ] || [ -z "$l_arm" ]; then
    bad "$n literals extract" \
        "registry='$l_reg' name='$l_nam' tag='$l_tag' arm64='$l_arm' -- a blank reads as agreement below"
  else
    ok "$n literals extract (all four non-empty)"

    if [ "$l_reg/$l_nam" = "$pin_repo" ]; then
      ok "$n's literal registry path equals the pin ($l_reg/$l_nam)"
    else
      bad "$n's literal registry path equals the pin" "got '$l_reg/$l_nam', pin says '$pin_repo'"
    fi

    if [ "$l_tag" = "$pin_tag" ]; then
      ok "$n's literal tag equals the pin ($l_tag)"
    else
      bad "$n's literal tag equals the pin" "got '$l_tag', pin says '$pin_tag'"
    fi

    if [ "$l_arm" = "$pin_tag" ]; then
      ok "$n's literal ARM64 tag equals the pin ($l_arm)"
    else
      bad "$n's literal ARM64 tag equals the pin" "got '$l_arm', pin says '$pin_tag' (one multi-arch tag serves both)"
    fi
  fi
done

# ---------------------------------------------------------------------------
# CONSUMER 3c: the binary release tag, in both shapes.
#
# The repository-checkout installers read it from the pin and refuse without it.
# The metal installer is curl-piped, so it carries a literal asserted equal here.
#
# WHY THIS MATTERS MORE THAN IT LOOKS: measured 2026-12-01, the old default
# `unstable-latest` was a real release with ZERO assets, so every asset URL built
# from it returned 404 while v0.9.29's returned 200. The default was not merely
# floating -- it was broken, and the only symptom is a failed download part-way
# through an install.
# ---------------------------------------------------------------------------
for n in $BINARY_PIN_READERS; do
  f="$REPO/scripts/$n"
  [ -f "$f" ] || { bad "$n exists" "not found at $f"; continue; }

  d="$(grep -nE '^FIRESTARR_BINARY_RELEASE_TAG=.*:-' "$f" || true)"
  if [ -z "$d" ]; then
    ok "$n has no defaulted binary release tag"
  else
    bad "$n has no defaulted binary release tag" "$(echo "$d" | head -2 | tr '\n' ' ')"
  fi

  if grep -qE '^FIRESTARR_BINARY_RELEASE_TAG="\$\(firestarr_pin_value FIRESTARR_BINARY_RELEASE_TAG\)"' "$f"; then
    ok "$n reads the binary release tag from the pin"
  else
    bad "$n reads the binary release tag from the pin" \
        "expected FIRESTARR_BINARY_RELEASE_TAG to be assigned from firestarr_pin_value"
  fi
done

for n in $BINARY_LITERAL_INSTALLERS; do
  f="$REPO/scripts/$n"
  [ -f "$f" ] || { bad "$n exists" "not found at $f"; continue; }

  d="$(grep -nE '^FIRESTARR_BINARY_RELEASE_TAG=.*:-' "$f" || true)"
  if [ -z "$d" ]; then
    ok "$n has no defaulted binary release tag"
  else
    bad "$n has no defaulted binary release tag" "$(echo "$d" | head -2 | tr '\n' ' ')"
  fi

  l_bin="$(grep -E '^FIRESTARR_BINARY_RELEASE_TAG=' "$f" | head -1 | cut -d'"' -f2)"
  if [ -z "$l_bin" ]; then
    bad "$n's literal binary release tag extracts" "extraction returned empty"
  elif [ "$l_bin" = "$pin_binary_tag" ]; then
    ok "$n's literal binary release tag equals the pin ($l_bin)"
  else
    bad "$n's literal binary release tag equals the pin" "got '$l_bin', pin says '$pin_binary_tag'"
  fi
done

# ---------------------------------------------------------------------------
# CONSUMER 4: the operator-facing requirements table. An operator reads this to
# decide what to pin, so a floating tag here is advice to be irreproducible.
# ---------------------------------------------------------------------------
req_refs="$(grep -oE "ghcr\.io/cwfmf/[A-Za-z0-9./-]+:[A-Za-z0-9._-]+" "$REQUIREMENTS" | sort -u || true)"
if [ -z "$req_refs" ]; then
  bad "the requirements table names a FireSTARR image" "extraction returned empty -- the table's shape changed"
else
  bad_req=""
  for r in $req_refs; do
    [ "$r" = "$pin_ref" ] || bad_req="$bad_req $r"
  done
  if [ -z "$bad_req" ]; then
    ok "every image reference in the requirements table matches the pin ($pin_ref)"
  else
    bad "every image reference in the requirements table matches the pin" \
        "non-matching:$bad_req (pin is $pin_ref)"
  fi
fi

# ---------------------------------------------------------------------------
# CONSUMER 5: the agency raster-preparation guide. It named the RETIRED path and
# tag `v0.9.7`, which returns 404 on both paths -- no tag in that registry has
# ever carried a `v` prefix.
# ---------------------------------------------------------------------------
if grep -q "$RETIRED_FRAGMENT" "$AGENCY_DOC"; then
  bad "the agency guide does not name the retired repository" \
      "$(grep -n "$RETIRED_FRAGMENT" "$AGENCY_DOC" | head -2 | tr '\n' ' ')"
else
  ok "the agency guide does not name the retired repository"
fi

vtag="$(grep -nE 'image \`?v[0-9]+\.[0-9]+\.[0-9]+' "$AGENCY_DOC" || true)"
if [ -z "$vtag" ]; then
  ok "the agency guide names no v-prefixed tag"
else
  bad "the agency guide names no v-prefixed tag" \
      "$(echo "$vtag" | head -2 | tr '\n' ' ') -- no tag in this registry has ever carried a v"
fi

if grep -q "$pin_tag" "$AGENCY_DOC"; then
  ok "the agency guide names the pinned tag ($pin_tag)"
else
  bad "the agency guide names the pinned tag" "'$pin_tag' does not appear in the file"
fi

echo
echo "firestarr_image_single_source: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
