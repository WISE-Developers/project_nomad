#!/usr/bin/env bash
#
# Step 20 — the FireSTARR image, the dataset, and the GDAL assertion.
#
# ALL THREE WERE THE THINGS THAT DIED WITH THE OLD BOX, and none of them turned
# out to need bespoke work:
#
#   image   — a tag the demo already names in its .env, pinned here BY DIGEST
#             because the tag floats.
#   dataset — installed by the repo's OWN committed installer from a year-picker
#             index. The "four tiles" that were on the old box are the UTM-zone-11
#             subset of one year directory, so there was nothing unique to lose.
#   GDAL    — already in the image via backend/Dockerfile. Nothing to install;
#             this asserts it rather than setting it up.
#
# Usage:  ./rehearse-20-firestarr-dataset.sh [--dry-run]

set -u
cd "$(dirname "$0")" || exit 1
. ./rehearse-00-config.sh

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

rehearse_banner "20 — FireSTARR image, dataset, GDAL"
rehearse_require_ssh || exit 1

# --- 1. resolve the image digest ---------------------------------------------
# A floating tag cannot certify a release: it can move between the rehearsal and
# the merge it is meant to gate. So resolve once, pin by digest, and REPORT drift
# against the value measured on the demo rather than failing silently either way.
echo "Resolving ${FIRESTARR_IMAGE_REPO}:${FIRESTARR_IMAGE_TAG} to a digest..."
if [ "$DRY" = "0" ]; then
    $REHEARSE_SSH "docker pull -q '${FIRESTARR_IMAGE_REPO}:${FIRESTARR_IMAGE_TAG}' >/dev/null" || {
        echo "REFUSED: could not pull the FireSTARR image." >&2; exit 1; }
    DIGEST="$($REHEARSE_SSH "docker image inspect '${FIRESTARR_IMAGE_REPO}:${FIRESTARR_IMAGE_TAG}' --format '{{index .RepoDigests 0}}'" 2>/dev/null | sed 's/.*@//' | tr -d '\r\n')"
else
    DIGEST="$FIRESTARR_DIGEST_EXPECTED"
    echo "  DRY RUN — using the recorded digest instead of pulling."
fi

case "$DIGEST" in
    sha256:*) : ;;
    *)
        echo "REFUSED: no digest resolved (got '${DIGEST:-<empty>}')." >&2
        echo "  NOTE: RepoDigests is a field of the IMAGE, not the container, and its" >&2
        echo "  error reads exactly like an absent digest. That is why this stops here" >&2
        echo "  instead of continuing with an empty pin." >&2
        exit 1 ;;
esac
echo "  resolved: ${DIGEST}"
if [ "$DIGEST" = "$FIRESTARR_DIGEST_EXPECTED" ]; then
    echo "  matches the digest measured against GHCR for this pinned tag on 2026-12-01."
else
    echo "  DRIFT — a PINNED three-part tag has moved, which it should not do."
    echo "    expected: ${FIRESTARR_DIGEST_EXPECTED}"
    echo "    now     : ${DIGEST}"
    echo "  Not fatal here: the rehearsal proceeds on the digest resolved NOW and this"
    echo "  line is the record that it differs. But on a pinned tag this is worth"
    echo "  raising before the release, unlike drift on a floating tag."
fi
PINNED="${FIRESTARR_IMAGE_REPO}@${DIGEST}"
echo "  FIRESTARR_IMAGE will be set to the DIGEST form: ${PINNED}"

# --- 2. the dataset, via the repo's own installer -----------------------------
echo "Installing the dataset for year(s): ${REHEARSE_DATASET_YEARS}"
if [ "$DRY" = "1" ]; then
    echo "  DRY RUN — would run scripts/install-firestarr-dataset.sh on the box with"
    echo "    FIRESTARR_DATASET_INDEX=${FIRESTARR_DATASET_INDEX}"
    echo "    FIRESTARR_DATASET_PATH=${FIRESTARR_DATASET_PATH}"
    echo "    FIRESTARR_DATASET_YEARS=${REHEARSE_DATASET_YEARS}   (suppresses the year prompt)"
    echo "    FIRESTARR_DOWNLOAD_DIR=${REHEARSE_DOWNLOAD_DIR}   (suppresses the folder prompt)"
else
    $REHEARSE_SSH "set -e
      cd '${APP}'
      python3 - <<'PY'
import pathlib
p = pathlib.Path('.env')
want = {
  'FIRESTARR_IMAGE': '${PINNED}',
  'FIRESTARR_DATASET_INDEX': '${FIRESTARR_DATASET_INDEX}',
  'FIRESTARR_DATASET_PATH': '${FIRESTARR_DATASET_PATH}',
}
lines = p.read_text().splitlines() if p.exists() else []
out, seen = [], set()
for ln in lines:
    k = ln.split('=',1)[0].strip() if '=' in ln else None
    if k in want: out.append(k+'='+want[k]); seen.add(k)
    else: out.append(ln)
for k,v in want.items():
    if k not in seen: out.append(k+'='+v)
p.write_text('\n'.join(out)+'\n')
print('  .env updated for image + dataset (no secrets touched)')
PY
      mkdir -p '${REHEARSE_DOWNLOAD_DIR}'
      # BOTH names are the installer's own non-interactive overrides, passed in
      # the ENVIRONMENT. It has no argument parsing at all, so a flag here is a
      # flag that does nothing -- the shape that already cost two boxes as
      # --non-interactive and NOMAD_VERSION in step 10.
      #   FIRESTARR_DATASET_YEARS  suppresses the year prompt   (run_year_picker)
      #   FIRESTARR_DOWNLOAD_DIR   suppresses the folder prompt (install flow)
      # scripts/__tests__/dataset_years_noninteractive.test.sh holds the
      # agreement between this invocation and those two overrides.
      FIRESTARR_DATASET_YEARS='${REHEARSE_DATASET_YEARS}' \
      FIRESTARR_DOWNLOAD_DIR='${REHEARSE_DOWNLOAD_DIR}' \
      ./scripts/install-firestarr-dataset.sh" || {
        echo "The dataset installer did not complete. Read its output; nothing retries here." >&2
        exit 1
    }
fi

# --- 3. verify the dataset landed, with a presence control --------------------
if [ "$DRY" = "0" ]; then
    echo "Verifying the dataset on the box..."
    for Y in $REHEARSE_DATASET_YEARS; do
        N="$($REHEARSE_SSH "ls -1 '${FIRESTARR_DATASET_PATH}/generated/grid/100m/${Y}' 2>/dev/null | wc -l" | tr -d ' \r\n')"
        echo "  year ${Y}: ${N} file(s) in generated/grid/100m/${Y}"
        # The demo's year dirs hold 64 files each, measured 2026-12-01. A year dir
        # with a handful of files is a partial download, which reads as success to
        # anything that only checks the directory exists.
        if [ "${N:-0}" -lt 8 ]; then
            echo "FAIL — year ${Y} looks partial or absent. On the demo a year dir holds 64" >&2
            echo "       files including checksums.txt and dataset.json." >&2
            exit 1
        fi
        CS="$($REHEARSE_SSH "test -f '${FIRESTARR_DATASET_PATH}/generated/grid/100m/${Y}/checksums.txt' && echo yes || echo no" | tr -d '\r\n')"
        echo "  year ${Y}: checksums.txt present = ${CS}"
        [ "$CS" = "yes" ] || { echo "FAIL — no checksums.txt for ${Y}." >&2; exit 1; }
    done
fi

# --- 4. GDAL: assert, do not install -----------------------------------------
echo "Asserting GDAL inside the Nomad image (nothing is installed)..."
if [ "$DRY" = "1" ]; then
    echo "  DRY RUN — would run: docker exec ${CONTAINER} command -v gdalwarp"
else
    GW="$($REHEARSE_SSH "docker exec ${CONTAINER} sh -lc 'command -v gdalwarp'" 2>/dev/null | tr -d '\r\n')"
    GV="$($REHEARSE_SSH "docker exec ${CONTAINER} sh -lc 'gdalwarp --version'" 2>/dev/null | tr -d '\r\n')"
    echo "  gdalwarp: ${GW:-<not found>}"
    echo "  version : ${GV:-<none>}"
    if [ -n "$GW" ]; then
        echo "PASS — GDAL ships in the image (backend/Dockerfile installs gdal-bin)."
        echo "  Measured on the demo 2026-12-01: /usr/bin/gdalwarp, GDAL 3.6.2."
    else
        echo "FAIL — no gdalwarp in the container. That contradicts backend/Dockerfile," >&2
        echo "       so investigate the image rather than installing it by hand here." >&2
        exit 1
    fi
fi
echo "Step 20 complete."
