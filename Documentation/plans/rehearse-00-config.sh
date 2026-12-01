#!/usr/bin/env bash
#
# Rehearsal configuration — the single place every other rehearse-*.sh reads.
# Source it; do not run it to "do" anything:  . ./rehearse-00-config.sh
#
# THE RULE THIS SET EXISTS TO ENFORCE (Franco, 2026-12-01): everything a
# rehearsal box needs is scripted and committed — provisioning, the starting
# version, the FireSTARR image, the dataset, any GDAL setup, and the acceptance
# checks. No manual, untracked changes on a test box. If a step has to be done
# by hand once to work out what it is, it becomes a script before the rehearsal
# counts.
#
# WHY IT EXISTS AT ALL. `nomad-rehearse` was killed 2026-12-01 and the stack on
# it was never written down: the FireSTARR image tag, the dataset, and the GDAL
# question all had to be re-derived from the running demo afterwards. Everything
# below carries where it was measured, so the next re-derivation is a re-read
# rather than an excavation.
#
# NO SECRETS IN THIS FILE OR ANY OTHER IN THIS SET. Credentials are prompted at
# run time by rehearse-40-oauth-credentials.sh, which reads them with `read -s`
# and reports a sha256 fingerprint rather than a value.

set -u

# --- The box -----------------------------------------------------------------
# Supplied by Circuit's provisioning script, which is committed in HER
# workspace and is the only thing that creates a box. Her script owns the
# purpose and the death date; this file only consumes the result.
#
# Export REHEARSE_SSH before sourcing, or set it here once the box exists.
: "${REHEARSE_SSH:=}"            # e.g. "ssh sage@<address>" — NOT hardcoded
: "${REHEARSE_HOST_LABEL:=nomad-rehearse}"

# --- Paths, mirroring the demo BY CHOICE -------------------------------------
# A rehearsal on a differently-shaped box rehearses a different upgrade, so
# these match the demo's measured layout rather than being convenient.
: "${APP:=/opt/nomad-app}"
: "${DATA:=/opt/nomad}"
: "${DB:=/opt/nomad/nomad.db}"
: "${CONTAINER:=nomad}"
: "${HOSTPORT:=53000}"
: "${COMPOSE_PROJECT_NAME:=nomad-app}"

# --- Modes -------------------------------------------------------------------
# NOMAD_AUTH_MODE is the one real decision here. The runbook's §0 says `oauth`;
# the throwaway OAuth app for the old box was deleted 2026-11-30 on Franco's
# instruction, and none of #570's four acceptance checks touches OAuth. So the
# default here is `simple`, and `oauth` is available by overriding it — which
# then requires rehearse-40 and a new app.
: "${NOMAD_AUTH_MODE:=simple}"
: "${NOMAD_DEPLOYMENT_MODE:=SAN}"
: "${FIRESTARR_EXECUTION_MODE:=docker}"

# --- The demo, which defines the starting version ----------------------------
# MEASURED, NEVER HARDCODED. The runbook is explicit that a rehearsal at the
# wrong starting version rehearses nothing, and a version written into a script
# goes stale silently — the board carried 0.47.0 for a week while production ran
# 0.54.0. So the starting version is read off the running demo at run time.
: "${DEMO_SSH:=ssh -p 5622 nomad@148.113.181.141}"

demo_running_version() {
    $DEMO_SSH "docker exec ${CONTAINER} cat /app/VERSION" 2>/dev/null | tr -d '\r\n'
}

# --- FireSTARR image ---------------------------------------------------------
# MEASURED on the demo 2026-12-01: FIRESTARR_IMAGE is
#   ghcr.io/cwfmf/firestarr-cpp/firestarr:main-latest
# and `main-latest` resolved there to
#   sha256:b4f8ca8b2ced7c3424191d28e8781d4c766e2664120ecbcb63591811820f257d
#
# NOTE A STALE REFERENCE IN THE REPO: .env.example:24 suggests
#   ghcr.io/cwfmf/firestarr/firestarr:0.9.20
# — a different registry path AND a different tag from what the demo runs. That
# line is not what production uses. Left alone here; flagged in the README.
#
# `main-latest` FLOATS. A rehearsal pinned to a floating tag is not reproducible
# — the tag can move between the rehearsal and the release it is meant to
# certify. So rehearse-20 resolves the digest and pins by digest, and compares
# what it resolved against the value below, reporting drift rather than hiding it.
: "${FIRESTARR_IMAGE_REPO:=ghcr.io/cwfmf/firestarr-cpp/firestarr}"
: "${FIRESTARR_IMAGE_TAG:=main-latest}"
: "${FIRESTARR_DIGEST_SEEN_ON_DEMO:=sha256:b4f8ca8b2ced7c3424191d28e8781d4c766e2664120ecbcb63591811820f257d}"

# --- Dataset -----------------------------------------------------------------
# MEASURED on the demo 2026-12-01. The dataset is NOT hand-copied tiles: it is
# installed by the repo's own committed installer from a year-picker index.
#   FIRESTARR_DATASET_INDEX = https://fgmfiles.spyd.com/datasets/nomad/index.json
#   installs into           generated/grid/100m/{year}/
#   years present on demo   2023 2024 2025 2026
#   one year dir holds      64 files, incl. checksums.txt, dataset.json, and
#                           tiles named dem_10_0.tif, dem_11_0.tif, fuel_… per UTM zone
#
# THIS IS WHAT "the four tiles" WERE. The `fuel_11_0/5` + `dem_11_0/5` set that
# was on the old box is the UTM-zone-11 subset of ONE year directory, not a
# bespoke artefact — so it is reproducible from the index, which is why nothing
# had to be recovered from the dead box in the end.
: "${FIRESTARR_DATASET_INDEX:=https://fgmfiles.spyd.com/datasets/nomad/index.json}"
: "${FIRESTARR_DATASET_PATH:=${DATA}}"
# Years to install. One year is enough for an upgrade rehearsal and is a far
# smaller download; set to "2023 2024 2025 2026" to mirror the demo exactly.
: "${REHEARSE_DATASET_YEARS:=2026}"

# --- GDAL --------------------------------------------------------------------
# THERE IS NOTHING TO SET UP, and that is a finding rather than an omission.
# backend/Dockerfile installs gdal-bin and libgdal-dev, so the Nomad image ships
# GDAL: measured in the demo's running container as /usr/bin/gdalwarp,
# GDAL 3.6.2. Nothing bespoke was ever done to "make gdalwarp work" on the old
# box, so nothing about it was lost with it. rehearse-20 asserts its presence
# rather than installing anything.

# --- Guard -------------------------------------------------------------------
rehearse_require_ssh() {
    if [ -z "${REHEARSE_SSH}" ]; then
        echo "REFUSED: REHEARSE_SSH is empty, so there is no box to act on." >&2
        echo "  The box comes from Circuit's committed provisioning script." >&2
        echo "  export REHEARSE_SSH='ssh user@address' and re-run." >&2
        return 1
    fi
    return 0
}

rehearse_banner() {
    echo "--- rehearsal step: ${1:-?} ---"
    echo "  box    : ${REHEARSE_HOST_LABEL} via ${REHEARSE_SSH:-<unset>}"
    echo "  app    : ${APP}    data: ${DATA}"
    echo "  modes  : auth=${NOMAD_AUTH_MODE} deploy=${NOMAD_DEPLOYMENT_MODE} exec=${FIRESTARR_EXECUTION_MODE}"
}
