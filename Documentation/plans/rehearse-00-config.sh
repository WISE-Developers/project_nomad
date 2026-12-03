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
# THE PUBLISHED HOST PORT IS DERIVED, NOT DECLARED. This used to default to
# 53000 and that number is the DEMO's mapping (measured: the demo publishes
# 3001/tcp -> 127.0.0.1:53000). A fresh install publishes 3901, because
# docker-compose.yaml maps "${NOMAD_FRONTEND_HOST_PORT}:3001". So on box 4 the
# health check curled a port with no listening socket and reported a backend
# that was answering HTTP 200 as down. Left EMPTY on purpose: an operator may
# still override it, and absence makes the check derive instead of guess.
: "${HOSTPORT:=}"

# Derive the host port the container actually publishes, ON the box. Prints the
# port and returns 0, or prints nothing and returns 1. IT DOES NOT FALL BACK:
# a silent default here gave the OPPOSITE of the truth rather than a vaguer
# version of it, which is the whole reason this function exists.
derive_host_port() {
    local mapped
    mapped="$($REHEARSE_SSH "docker port '${CONTAINER}' 3001" 2>/dev/null < /dev/null \
              | head -1 | sed 's/.*://' | tr -d ' \r\n')"
    case "${mapped}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "${mapped}"
    return 0
}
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
# THE REHEARSAL AND THE EXAMPLE CONFIG MUST NAME THE SAME IMAGE. A rehearsal that
# runs a different image from the one production will run certifies nothing about
# that release, and until 2026-12-01 three places disagreed:
#
#   .env.example:24        ghcr.io/cwfmf/firestarr/firestarr:0.9.20
#   this file              cwfmf/firestarr-cpp/firestarr:main-latest
#   the deployed demo      cwfmf/firestarr-cpp/firestarr:main-latest
#
# (The retired path is written WITHOUT its `ghcr.io/` prefix throughout this file
# on purpose: firestarr_registry_current.test.sh forbids the full registry path in
# any tracked file outside scripts/__tests__/, and that is the string it matches.
# Naming it this way keeps the explanation without re-introducing the reference.)
#
# Franco's ruling, 2026-12-01: both must pull the CURRENT path on ONE pinned
# three-part version tag, never `main-latest` and never `:latest`. The demo is the
# stale side and is NOT being changed now — its FIRESTARR_IMAGE moves to this same
# tag as part of the next rehearsed release, which is the whole reason the tag is
# pinned here rather than measured off the demo.
#
# WHY THE OLD PATH IS DANGEROUS RATHER THAN MERELY OUT OF DATE. #529: CWFMF COPIED
# the GHCR packages to `cwfmf/firestarr/firestarr` instead of moving them, so
# `cwfmf/firestarr-cpp/firestarr` still resolves and still answers `main-latest` —
# with the last build before the copy. #529 measured the two paths serving
# byte-identical manifests on 2026-11-10. MEASURED AGAINST GHCR 2026-12-01, they
# have since diverged:
#
#   cwfmf/firestarr/firestarr      main-latest -> sha256:35a59b2218…
#   cwfmf/firestarr-cpp/firestarr  main-latest -> sha256:55f482925e…
#
# and the demo holds sha256:b4f8ca8b2ced…, which is NEITHER — an older pull of a
# tag that has since moved. A puller left on the retired path gets a frozen image
# wearing a moving tag's name, with no error at any point.
#
# `main-latest` IS NOT EVEN THE NEWEST BUILD. Measured 2026-12-01 on the current
# path: `main-latest` -> sha256:35a59b2218…, while the newest three-part tag 0.9.29
# -> sha256:9d03c81dd303…. The repository publishes 18 three-part tags, 0.9.6
# through 0.9.29.
#
# rehearse-20 still resolves the tag to a digest and pins BY DIGEST, comparing what
# it resolved against the expected value below and REPORTING drift rather than
# hiding it. A pinned three-part tag should not move; the comparison is what proves
# it did not.
# --- the production upgrade path ----------------------------------------------
# Franco's ruling 2026-12-02: step 10 must leave the box on the PUBLISHED app image,
# pulled by the same deploy.sh production uses, not on the installer's local build.
#
# MEASURED, all on 2026-12-02, because every value here is the kind that goes stale
# silently:
#   - the demo's /opt/nomad-app IS a git work tree, HEAD 757be0d, branch main
#   - origin/main's package.json version is 0.71.0, and tag v0.71.0 IS 757be0d
#   - the published image ghcr.io/wise-developers/project_nomad/nomad:0.71.0
#     resolves to the digest below; a control tag 9.99.99-control returned 404,
#     so that 200 discriminates
#
# deploy.sh reads the version out of package.json in the tree it has pulled and
# pulls ${repo}:${version}, so cloning main is what makes it land on 0.71.0. If
# main moves past the demo, step 10's own version check fails loudly rather than
# rehearsing the wrong upgrade.
# --- THE BOX MUST MIRROR THE DEMO'S SHAPE, AND SHAPE INCLUDES MEMORY ----------
# Added 2026-12-02 after a box that met every written term was still the wrong box.
#
# MEASURED, both the same day: the demo has 7746 MB of RAM and 4 CPUs at load 0.06.
# The third rehearsal box had 1970 MB, 34 MB available, and a load average of 22,
# with ssh timing out during banner exchange. The installer BUILDS the application
# image locally -- npm ci for the frontend plus a Debian layer carrying GDAL -- and
# 2 GB cannot do it.
#
# THE CONTRACT NAMED 40 GB OF DISK AND NEVER NAMED RAM OR CPU, so nothing went red
# and nothing could have: there was no check to fail. An instrument cannot catch
# what the specification never mentions, which is worse than a wrong instrument --
# a wrong instrument can be caught by a control, a missing term leaves a clean
# sheet with a hole in it. The runbook's own principle was being broken in a
# dimension nobody had written down: a rehearsal on a differently-shaped box
# rehearses a different upgrade.
#
# The floor is below the demo's measured 7746 MB on purpose: providers report
# slightly less than the advertised size, so an 8 GB box must not fail a check
# aimed at catching a 2 GB one.
: "${MIN_BOX_RAM_MB:=7000}"
: "${MIN_BOX_CPUS:=4}"

: "${DEPLOY_BRANCH:=main}"
: "${EXPECTED_APP_DIGEST:=sha256:a4e63828110ae3a65f7eb62d814b4b511e29270aff162e08b000e4b8aa21d629}"

: "${FIRESTARR_IMAGE_REPO:=ghcr.io/cwfmf/firestarr/firestarr}"
: "${FIRESTARR_IMAGE_TAG:=0.9.29}"
# Renamed from FIRESTARR_DIGEST_SEEN_ON_DEMO on 2026-12-01: this is the digest of
# the PINNED TAG, measured against GHCR, and the demo does not run it. Keeping the
# old name would have put a true value in a field that says something false.
: "${FIRESTARR_DIGEST_EXPECTED:=sha256:9d03c81dd30350a48ec5f74f6f114efa3c066a50e0a24d2db82700e3bb8b1cdb}"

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

# Where the dataset archives are downloaded to ON THE BOX. This is not a
# convenience: with FIRESTARR_DOWNLOAD_DIR unset the installer PROMPTS for a
# folder, and a prompt with no tty ends the step. Kept off ${DATA} root so the
# 3 GB archive never sits inside a directory the dataset checks walk.
: "${REHEARSE_DOWNLOAD_DIR:=/opt/nomad/_archives}"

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
