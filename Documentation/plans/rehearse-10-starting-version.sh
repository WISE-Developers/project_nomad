#!/usr/bin/env bash
#
# Step 10 — bring a bare box to the demo's CURRENT version.
#
# The runbook is explicit: a rehearsal at the wrong starting version rehearses
# nothing. So this reads the version off the RUNNING demo rather than taking it
# from a constant, then installs that version on the rehearsal box using the
# repo's own committed installer.
#
# WHAT THIS DOES NOT DO: it does not create a box, and it does not upgrade
# anything. Creating the box is Circuit's committed provisioning script. The
# upgrade under test is the runbook's §3, run after step 30 has a baseline.
#
# Usage:  ./rehearse-10-starting-version.sh [--dry-run]

set -u
cd "$(dirname "$0")" || exit 1
. ./rehearse-00-config.sh

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

rehearse_banner "10 — starting version"
rehearse_require_ssh || exit 1

# --- the version, measured ----------------------------------------------------
echo "Reading the demo's running version..."
VER="$(demo_running_version)"
case "$VER" in
    [0-9]*.[0-9]*.[0-9]*) : ;;
    *)
        echo "REFUSED: the demo returned no usable version (got '${VER:-<empty>}')." >&2
        echo "  An empty read and a down container are indistinguishable here, so this" >&2
        echo "  stops rather than installing a guessed version." >&2
        exit 1 ;;
esac
echo "  demo is running: ${VER}"
echo "  CONTROL: that value came from /app/VERSION inside the demo's container,"
echo "           not from this script and not from the board."

# --- what will be installed ---------------------------------------------------
IMAGE="ghcr.io/wise-developers/project_nomad/nomad:${VER}"
echo "  will install : ${IMAGE}"

if [ "$DRY" = "1" ]; then
    echo "DRY RUN — nothing was sent to the box."
    exit 0
fi

# --- refuse to clobber an existing install ------------------------------------
# A rehearsal box is cheap, but silently reinstalling over a half-finished state
# is how a rehearsal measures the wrong thing.
EXISTING="$($REHEARSE_SSH "test -d ${APP} && echo yes || echo no" 2>/dev/null | tr -d '\r\n')"
if [ "$EXISTING" = "yes" ]; then
    echo "REFUSED: ${APP} already exists on ${REHEARSE_HOST_LABEL}." >&2
    echo "  This step is for a BARE box. If the box is meant to be reused, destroy" >&2
    echo "  and re-provision it from Circuit's script so the starting state is known." >&2
    exit 1
fi

# --- install ------------------------------------------------------------------
# The installer is the repo's own, so the rehearsal exercises the shipped path
# rather than a parallel one invented here.
echo "Installing Nomad ${VER} on ${REHEARSE_HOST_LABEL} via the committed installer..."
$REHEARSE_SSH "set -e
  sudo mkdir -p '${APP}' '${DATA}'
  sudo chown -R \"\$(id -u):\$(id -g)\" '${APP}' '${DATA}'
  cd '${APP}'
  curl_or_wget() {
    if command -v curl >/dev/null 2>&1; then curl -fsSL \"\$1\" -o \"\$2\"
    elif command -v wget >/dev/null 2>&1; then wget -qO \"\$2\" \"\$1\"
    else echo 'no curl or wget on the box' >&2; exit 1; fi
  }
  curl_or_wget 'https://raw.githubusercontent.com/WISE-Developers/project_nomad/v${VER}/scripts/install-nomad-san-docker.sh' install-nomad-san-docker.sh
  chmod +x install-nomad-san-docker.sh
  COMPOSE_PROJECT_NAME='${COMPOSE_PROJECT_NAME}' \
  NOMAD_DEPLOYMENT_MODE='${NOMAD_DEPLOYMENT_MODE}' \
  NOMAD_AUTH_MODE='${NOMAD_AUTH_MODE}' \
  FIRESTARR_EXECUTION_MODE='${FIRESTARR_EXECUTION_MODE}' \
  NOMAD_DATA_PATH='${DATA}' \
  FIRESTARR_DATASET_PATH='${FIRESTARR_DATASET_PATH}' \
  NOMAD_VERSION='${VER}' \
  ./install-nomad-san-docker.sh --non-interactive" || {
    echo "The installer did not complete. Nothing here retries it: read its output." >&2
    exit 1
}

# --- prove the starting version, on the box ----------------------------------
echo "Verifying the installed version ON THE BOX, with a control..."
GOT="$($REHEARSE_SSH "docker exec ${CONTAINER} cat /app/VERSION" 2>/dev/null | tr -d '\r\n')"
echo "  box /app/VERSION = ${GOT:-<empty>}"
echo "  demo /app/VERSION = ${VER}"
if [ -n "$GOT" ] && [ "$GOT" = "$VER" ]; then
    echo "PASS — the box starts at the demo's current version."
else
    echo "FAIL — the box is NOT at the demo's version. A rehearsal from here measures" >&2
    echo "       a different upgrade, so it does not count." >&2
    exit 1
fi
