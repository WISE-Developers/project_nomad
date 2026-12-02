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
# THIS LINE USED TO LIE, measured on a real box 2026-12-02. It printed
# "will install ghcr.io/wise-developers/project_nomad/nomad:${VER}" as though the
# installer pulled the published image. It does not: the v0.71.0 SAN docker
# installer runs `docker compose build` and has no pull path for the app image and
# no NOMAD_APP_IMAGE knob, so it BUILDS from the source tarball and tags the result
# `nomad:latest`. The demo, by contrast, is upgraded by deploy.sh, which pulls the
# published artefact. So the box matches the demo's VERSION STRING and its source
# tree, not its binary.
IMAGE="ghcr.io/wise-developers/project_nomad/nomad:${VER}"
echo "  target version : ${VER}  (published image for reference: ${IMAGE})"
echo "  NOTE: this installer BUILDS the app image from the ${VER} source tarball and"
echo "        tags it nomad:latest. It does not pull the published image, and has no"
echo "        option to — so the installer alone leaves the box at the demo's version"
echo "        and source tree, but NOT at the demo's binary."
echo "  SO THIS STEP DOES NOT STOP THERE. After the installer it converts ${APP} into"
echo "        a git work tree at origin/${DEPLOY_BRANCH} and runs the SHIPPED"
echo "        scripts/deploy.sh, which pulls the published image, and then asserts the"
echo "        running image's digest equals:"
echo "          ${EXPECTED_APP_DIGEST}"
echo "        A version string is not an artefact; the digest is what tells a pulled"
echo "        image from a locally built one."

if [ "$DRY" = "1" ]; then
    echo "DRY RUN — nothing was sent to the box."
    exit 0
fi

# --- THE BOX'S SHAPE, FIRST, BEFORE ANYTHING IS DOWNLOADED OR BUILT -----------
# Franco 2026-12-02: "Add RAM and CPU to the box contract and to step 10's
# preflight checks, so an undersized box fails at the start instead of thrashing."
#
# The third box failed by thrashing: 1970 MB against the demo's 7746, load average
# 22, ssh timing out during banner exchange, forty minutes into a build that could
# never finish. An undersized box has to be caught in the first seconds, not
# discovered when the instrument stops answering.
#
# Read as two separate values, each with its own refusal, because "could not
# measure" and "measured and too small" are different faults: an empty read from a
# broken command would otherwise compare as 0 and refuse with a confident number
# it never obtained.
echo "Checking the box's shape against the demo's..."
BOX_RAM_MB="$($REHEARSE_SSH "free -m | awk '/^Mem:/{print \$2}'" 2>/dev/null | tr -d '\r\n')"
BOX_CPUS="$($REHEARSE_SSH "nproc" 2>/dev/null | tr -d '\r\n')"

case "$BOX_RAM_MB" in
    ''|*[!0-9]*)
        echo "REFUSED: could not read the box's memory (got '${BOX_RAM_MB:-<empty>}')." >&2
        echo "  This is NOT 'the box is too small' — it is 'the check did not run'." >&2
        exit 1 ;;
esac
case "$BOX_CPUS" in
    ''|*[!0-9]*)
        echo "REFUSED: could not read the box's CPU count (got '${BOX_CPUS:-<empty>}')." >&2
        echo "  This is NOT 'the box is too small' — it is 'the check did not run'." >&2
        exit 1 ;;
esac

echo "  box : ${BOX_RAM_MB} MB RAM, ${BOX_CPUS} CPU(s)"
echo "  need: ${MIN_BOX_RAM_MB} MB RAM, ${MIN_BOX_CPUS} CPU(s)   (demo measured 7746 MB / 4 CPUs)"

SHAPE_BAD=0
if [ "$BOX_RAM_MB" -lt "$MIN_BOX_RAM_MB" ]; then
    echo "REFUSED: ${BOX_RAM_MB} MB of RAM is below the ${MIN_BOX_RAM_MB} MB floor." >&2
    echo "  The installer BUILDS the application image on this box — npm ci for the" >&2
    echo "  frontend plus a Debian layer carrying GDAL. A 2 GB box does not fail" >&2
    echo "  cleanly at that; it thrashes until ssh stops answering." >&2
    SHAPE_BAD=1
fi
if [ "$BOX_CPUS" -lt "$MIN_BOX_CPUS" ]; then
    echo "REFUSED: ${BOX_CPUS} CPU(s) is below the ${MIN_BOX_CPUS} the demo has." >&2
    echo "  A rehearsal on a differently-shaped box rehearses a different upgrade," >&2
    echo "  and shape includes this." >&2
    SHAPE_BAD=1
fi
[ "$SHAPE_BAD" -eq 0 ] || {
    echo "  Ask for a box mirroring the demo. Nothing has been sent to this one." >&2
    exit 1
}
echo "  PASS — the box mirrors the demo closely enough to rehearse on."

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
# rather than a parallel one invented here. And it is fetched at the RELEASE TAG of
# the demo's version, not from dev: the box must start where production is, so it
# must be built by the installer production was built by.
#
# TWO DEFECTS FIXED 2026-12-02, both found by reading the v0.71.0 installer itself
# before any box existed. Each would have cost a full restart on a fresh box,
# because a rehearsal with a hand-patched step does not count.
#
# 1. THE VERSION VARIABLE WAS THE WRONG NAME, so the pin did nothing. This passed
#    `NOMAD_VERSION`, which that installer never reads. It reads `VERSION`
#    (`VERSION="${VERSION:-latest}"`), and on `latest` it calls the GitHub API for
#    the newest RELEASE tag -- which is whatever `main` has published, NOT
#    necessarily the demo's version. So the box would have been built at the wrong
#    starting version while every variable looked set. The documented form carries
#    the `v` prefix (`VERSION=v0.4.2`), matching the git tag rather than the image
#    tag, which is the same prefix asymmetry recorded in scripts/firestarr-image.pin.
#    Step 10's own verification WOULD have caught the result and exited 1 -- but as
#    a failed rehearsal, not as a fixable script bug, which is the expensive way to
#    learn it.
#
# 3. INSTALL_DIR WAS NOT SET, so the tree landed one directory deeper than every
#    later step looks. Measured on a real box: the installer defaults INSTALL_DIR to
#    `./project_nomad`, so running it from ${APP} extracted to
#    `/opt/nomad-app/project_nomad` and wrote the .env there. Step 30's check 2
#    reads `${APP}/.env` and its check 1 does `cd ${APP}`, so both would have been
#    pointed at a path that does not exist -- and `cd` failing is not the same error
#    as a check failing, so the acceptance run would have been confusing rather than
#    conclusive. `INSTALL_DIR='${APP}'` is now passed explicitly.
#
# 2. `--non-interactive` WAS A FLAG THAT DOES NOTHING. That installer has no
#    argument parsing at all -- no `case` on `$1`, no `while`/`shift` -- so the flag
#    was silently ignored and bought exactly nothing, while reading like a
#    guarantee. It DOES prompt for the compose project name, and its prompt returns
#    non-zero when `read` fails, so the real mechanism is CLOSING STDIN: with
#    `< /dev/null` a prompt takes the non-interactive path instead of hanging
#    forever against an ssh session with no terminal.
# 4. PRE-CREATING ${APP} WITH sudo MADE THE INSTALLER REFUSE TO PROCEED. Measured on
#    a real box 2026-12-02, second attempt: the installer's "directory exists" branch
#    tries `mv "$INSTALL_DIR" "$INSTALL_DIR.backup"`, which needs write on the PARENT
#    directory, i.e. root on /opt. The box's sudoers grants exactly
#    `mkdir -p /opt/*` and `chown * /opt/*` and nothing else, so the move failed with
#    "Permission denied" and the install stopped having downloaded the tarball.
#    `sudo mv` is refused outright, and `chown` cannot be used on /opt ITSELF because
#    the permitted pattern is `/opt/*`, which does not match `/opt`.
#
#    So the directory is NOT pre-created any more. The installer creates it, which
#    means its backup branch is never entered, and the rehearsal needs no sudo at
#    all. The box contract changes instead: /opt must be WRITABLE BY THE LOGIN USER.
#    That is also closer to production, where /opt/nomad-app is owned by the app
#    user -- deploy.sh carries a repair_ownership step for precisely this.
echo "Installing Nomad ${VER} on ${REHEARSE_HOST_LABEL} via the committed installer..."
$REHEARSE_SSH "set -e
  PARENT=\"\$(dirname '${APP}')\"
  if [ ! -w \"\$PARENT\" ]; then
    echo \"REFUSED: \$PARENT is not writable by \$(id -un).\" >&2
    echo '  The rehearsal box must have the parent of ${APP} WRITABLE BY THE LOGIN' >&2
    echo '  USER. sudo is deliberately NOT used here: pre-creating ${APP} with sudo' >&2
    echo '  makes the installer try to mv it aside, which needs root on that parent' >&2
    echo '  and fails after the download, leaving a half-made install.' >&2
    exit 1
  fi
  if [ -e '${APP}' ]; then
    echo 'REFUSED: ${APP} already exists, so the installer would try to back it up by' >&2
    echo '  moving it aside. This step requires the installer to CREATE it, on a' >&2
    echo '  genuinely bare box.' >&2
    exit 1
  fi
  mkdir -p '${DATA}'
  # The installer resolves INSTALL_DIR to an absolute path, so where it is RUN from
  # does not affect where it installs. Run it from the home directory to avoid
  # leaving a downloaded script in the shared parent.
  cd \"\$HOME\"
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
  INSTALL_DIR='${APP}' \
  VERSION='v${VER}' \
  ./install-nomad-san-docker.sh < /dev/null" || {
    echo "The installer did not complete. Nothing here retries it: read its output." >&2
    exit 1
}

# --- make the box a git work tree, because deploy.sh IS the production path ----
# Franco's ruling 2026-12-02: the box must end on the PUBLISHED image, pulled by
# the same deploy.sh the demo is upgraded with — not on the installer's local build.
#
# WHY A GIT TREE IS REQUIRED AND NOT A PREFERENCE. deploy.sh runs
# `git rev-parse --short HEAD` under `set -euo pipefail` with NO handling for a
# non-repository, so on the installer's tarball extract it aborts on its first
# real command. Measured, not assumed: there is no `--git-dir` probe, no
# `is-inside-work-tree` guard and no "not a git repo" branch anywhere in it.
#
# AND THIS MAKES THE BOX MATCH PRODUCTION RATHER THAN DIVERGE FROM IT. Measured on
# the demo the same day: /opt/nomad-app IS a git work tree, HEAD 757be0d, branch
# main, package.json 0.71.0. Measured against the remote: origin/main's
# package.json is 0.71.0 and tag v0.71.0 is 757be0d — the same commit. So cloning
# main here reproduces the demo's shape exactly, and deploy.sh then reads 0.71.0
# out of package.json and pulls that published tag.
#
# `git reset --hard` does not remove untracked files, so the installer's .env
# survives it. That matters: deploy.sh refuses without .env's required keys.
echo "Converting ${APP} into a git work tree at origin/${DEPLOY_BRANCH} (deploy.sh requires one)..."
$REHEARSE_SSH "set -e
  cd '${APP}'
  if [ ! -d .git ]; then
    git init -q
    git remote add origin 'https://github.com/WISE-Developers/project_nomad.git'
  fi
  git fetch -q --depth 1 origin '${DEPLOY_BRANCH}'
  git reset -q --hard FETCH_HEAD
  git checkout -q -B '${DEPLOY_BRANCH}' FETCH_HEAD
  git branch -q --set-upstream-to='origin/${DEPLOY_BRANCH}' '${DEPLOY_BRANCH}' 2>/dev/null || true
  echo \"  HEAD now: \$(git rev-parse --short HEAD) on \$(git rev-parse --abbrev-ref HEAD)\"
  echo \"  package.json version: \$(sed -n 's/.*\\\"version\\\"[[:space:]]*:[[:space:]]*\\\"\\([^\\\"]*\\)\\\".*/\\1/p' package.json | head -1)\"
  test -f .env || { echo 'REFUSED: the installer left no .env, so deploy.sh would refuse' >&2; exit 1; }
" || { echo "Could not make ${APP} a git work tree." >&2; exit 1; }

# --- the production upgrade path, run for real --------------------------------
echo "Running the SHIPPED deploy.sh so the box pulls the published image..."
$REHEARSE_SSH "set -e
  cd '${APP}'
  test -x scripts/deploy.sh || chmod +x scripts/deploy.sh
  ./scripts/deploy.sh --branch '${DEPLOY_BRANCH}' < /dev/null
" || {
    echo "deploy.sh did not complete. Nothing here retries it: read its output." >&2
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

# --- prove it is the PUBLISHED artefact, not a local build --------------------
# A version string is not an artefact. The first run of this step built the image
# from source and tagged it `nomad:latest`, and /app/VERSION read 0.71.0 all the
# same — so the version check above passed while the box ran a different binary
# from production. This is the check that tells those two apart.
#
# RepoDigests IS A FIELD OF THE IMAGE, NOT THE CONTAINER. `docker inspect
# <container> --format '{{index .RepoDigests 0}}'` always errors, and its error
# reads exactly like an ABSENT digest — which is the "built locally, not pulled"
# verdict this check exists to detect. So resolve the image id first, then inspect
# the IMAGE. (Recorded in the deployment runbook from 2026-11-17.)
echo "Verifying the RUNNING image is the published one, by digest..."
IMG="$($REHEARSE_SSH "docker inspect ${CONTAINER} --format '{{.Image}}'" 2>/dev/null | tr -d '\r\n')"
RUN_DIGEST="$($REHEARSE_SSH "docker image inspect '${IMG}' --format '{{index .RepoDigests 0}}'" 2>/dev/null | tr -d '\r\n')"
RUN_DIGEST="${RUN_DIGEST##*@}"
echo "  running image id : ${IMG:-<empty>}"
echo "  running digest   : ${RUN_DIGEST:-<empty>}"
echo "  expected digest  : ${EXPECTED_APP_DIGEST}"
case "$RUN_DIGEST" in
    sha256:*) : ;;
    *)
        echo "FAIL — no digest on the running image (got '${RUN_DIGEST:-<empty>}')." >&2
        echo "       An image with NO RepoDigests was built locally and never pulled," >&2
        echo "       which is exactly the state this check exists to catch." >&2
        exit 1 ;;
esac
if [ "$RUN_DIGEST" = "$EXPECTED_APP_DIGEST" ]; then
    echo "PASS — the box runs the published image, pulled, by digest."
else
    echo "FAIL — the running image is not the published one." >&2
    echo "       running  : ${RUN_DIGEST}" >&2
    echo "       expected : ${EXPECTED_APP_DIGEST}" >&2
    echo "       Either deploy.sh built instead of pulling, or the published tag moved." >&2
    exit 1
fi
