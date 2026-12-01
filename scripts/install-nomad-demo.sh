#!/bin/bash
#
# Project Nomad — Demo Installer (SAN + Docker, headless)
#
# Replicates the main installer's SAN + Docker + all-defaults flow
# (install_nomad_setup.sh main()/install_all_docker()), with these changes:
#   - Non-interactive (no prompts)
#   - Pins Nomad to a specific release tag (positional arg)
#   - Dataset install is idempotent (skipped if .dataset_source marker is current)
#   - Does NOT start the stack (installer installs, does not instantiate)
#
# Usage:
#   ./install.sh --demo v0.10.0 [--dry-run]
#   ./scripts/install-nomad-demo.sh v0.10.0 [--dry-run]
#
# Values not set by this installer (OAuth creds, splash config, BETTER_AUTH_*,
# etc.) are preserved as a side effect of `update_env_value` only touching
# keys the main installer explicitly writes — same behaviour as main.
#

set -e

# ---- Parse args --------------------------------------------------------
NOMAD_VERSION=""
DRY_RUN=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help)
            cat <<USAGE
Usage: $0 <nomad-version-tag> [--dry-run]

  <nomad-version-tag>   Required. Git tag to pin Nomad to (e.g., v0.10.0).
  --dry-run             Show what would be done without making changes.
USAGE
            exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 2 ;;
        *)
            if [ -z "$NOMAD_VERSION" ]; then NOMAD_VERSION="$1"; else
                echo "Unexpected argument: $1" >&2; exit 2
            fi
            shift ;;
    esac
done
[ -n "$NOMAD_VERSION" ] || { echo "Usage: $0 <nomad-version-tag> [--dry-run]" >&2; exit 2; }

# ---- Paths -------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$PROJECT_DIR/.env"
ENV_EXAMPLE="$PROJECT_DIR/.env.example"

# ---- Same FireSTARR image defaults as the main installer ---------------
# Docker default is pinned by digest to a verified-working build (v0.9.11,
# revision 7070574b46). FireSTARR v0.9.12-alpha-2 introduced an x/y
# transpose regression — see https://github.com/CWFMF/firestarr/issues/17.
# Keep these in sync with scripts/install_nomad_setup.sh.
FIRESTARR_REGISTRY="ghcr.io/cwfmf/firestarr"
FIRESTARR_IMAGE_NAME="firestarr"
# THE TAG COMES FROM THE PIN AND NOWHERE ELSE, and there is no fallback.
#
# This used to read `FIRESTARR_IMAGE_TAG` defaulted to `main-latest`, a tag that
# follows the tip of CWFMF's `main`. So two fresh installs on different days got
# different engine builds, with nothing anywhere recording which. A silent default
# is a lie: the install looks fine while running on an assumption nobody chose.
#
# scripts/firestarr-image.pin is the single source. .env.example, the rehearsal
# config, the operator requirements table and the agency raster guide are all held
# equal to it by scripts/__tests__/firestarr_image_single_source.test.sh, so a bump
# in one place without the others turns that suite red.
#
# IF THE PIN IS ABSENT THIS REFUSES. It does not fall back, because the value it
# would fall back to is the exact defect being removed. Running this installer
# standalone, without the file beside it, is therefore a hard stop by design.
FIRESTARR_IMAGE_PIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/firestarr-image.pin"
if [ ! -f "$FIRESTARR_IMAGE_PIN" ]; then
    echo "REFUSED: the FireSTARR image pin is missing." >&2
    echo "  expected at: $FIRESTARR_IMAGE_PIN" >&2
    echo "" >&2
    echo "  This installer does not choose a FireSTARR image of its own, and it will" >&2
    echo "  not substitute one. Run it from a full checkout of the repository, or put" >&2
    echo "  scripts/firestarr-image.pin next to this script." >&2
    exit 1
fi

# Read with grep, never sourced: a parse error in a sourced file prints the line it
# choked on, and sourcing runs whatever the file happens to contain.
firestarr_pin_value() {
    grep -E "^$1=" "$FIRESTARR_IMAGE_PIN" | head -1 | sed "s/^$1=//" | tr -d "\"' \r"
}

FIRESTARR_IMAGE_TAG="$(firestarr_pin_value FIRESTARR_IMAGE_TAG)"
if [ -z "$FIRESTARR_IMAGE_TAG" ]; then
    echo "REFUSED: FIRESTARR_IMAGE_TAG is not set in the FireSTARR image pin." >&2
    echo "  file: $FIRESTARR_IMAGE_PIN" >&2
    echo "  expected a line of the form: FIRESTARR_IMAGE_TAG=0.9.29" >&2
    exit 1
fi

# ONE multi-arch tag serves x86_64 and ARM64 — Docker selects the matching
# architecture from the manifest list. The per-architecture variable is kept
# because the image-choice menus below still read it, but it is no longer a
# separate decision that can drift from the pin.
FIRESTARR_IMAGE_TAG_ARM64="$FIRESTARR_IMAGE_TAG"

# Build a fully-qualified image reference. Treats values starting with
# "sha256:" as digest pins (uses "@") and everything else as tags (uses ":").
firestarr_image_ref() {
    local ref="$1"
    if [[ "$ref" == sha256:* ]]; then
        echo "${FIRESTARR_REGISTRY}/${FIRESTARR_IMAGE_NAME}@${ref}"
    else
        echo "${FIRESTARR_REGISTRY}/${FIRESTARR_IMAGE_NAME}:${ref}"
    fi
}

# Confirm a FireSTARR image reference actually resolves, BEFORE the install completes
# (#326's open follow-up; made urgent by the CWFMF repository rename, #529).
#
# WHY THIS EXISTS. #326: four installers pinned a FireSTARR digest that had stopped
# existing in the registry. The install completed cleanly and then EVERY MODEL RUN DIED
# with exit 1, reproduced on a fresh Ubuntu 24.04 box. Its own follow-up named the gap
# and nothing closed it: "the installer does not verify the configured image resolves ...
# the first sign of trouble is a failed model run, a long way from the cause."
#
# A floating tag can 404 just as easily as a digest: a renamed channel, a pruned package,
# a typo'd FIRESTARR_IMAGE_TAG override. CWFMF has just renamed the source repository, and
# the GHCR packages did NOT follow the rename — so the registry path is about to change
# and this is exactly when a wrong one gets shipped.
#
# WHAT IT DOES NOT DO. `manifest inspect` answers "can this be pulled", never "is this the
# build we meant". The tag now comes pinned from scripts/firestarr-image.pin, so this
# check answers a narrower question than it used to: whether the PINNED image can be
# pulled. It is still not a substitute for the pin itself.
#
# Returns 0 when the reference resolves, 1 when it does not.
verify_firestarr_image() {
    local ref="$1"

    # No docker, no question to answer — metal installs never pull this.
    command -v docker >/dev/null 2>&1 || return 0

    if docker manifest inspect "$ref" >/dev/null 2>&1; then
        return 0
    fi

    # Distinguish "the registry says no" from "we could not ask", because a down
    # daemon and a missing image look identical from the caller's side.
    if ! docker info >/dev/null 2>&1; then
        print_warning "Could not reach the Docker daemon to verify $ref — skipping the image check"
        return 0
    fi

    print_error "The configured FireSTARR image does not resolve: $ref"
    echo ""
    echo "    The install would finish and then every model run would fail, which is"
    echo "    what happened in #326 — the failure appears a long way from this cause."
    echo ""
    echo "    Likely reasons:"
    echo "      1. The registry path has moved (CWFMF renamed the source repository)"
    echo "      2. FIRESTARR_IMAGE_TAG names a tag that does not exist in that package"
    echo "      3. The package is private, or this host is not logged in to the registry"
    echo ""
    echo "    Check what the registry actually serves:"
    echo "      docker manifest inspect $ref"
    echo ""
    return 1
}

# ---- Printing ----------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; MAGENTA='\033[0;35m'; NC='\033[0m'
hr()    { echo -e "${CYAN}══════════════════════════════════════════════════════════════${NC}"; }
step()  { echo -e "${GREEN}▶${NC} $1"; }
info()  { echo -e "${CYAN}ℹ${NC} $1"; }
warn()  { echo -e "${YELLOW}⚠${NC} $1"; }
ok()    { echo -e "${GREEN}✔${NC} $1"; }
fail()  { echo -e "${RED}✖${NC} $1" >&2; exit 1; }
dry()   { echo -e "${MAGENTA}[DRY RUN]${NC} $1"; }
run_cmd() { if [ "$DRY_RUN" = true ]; then dry "Would run: $*"; else "$@"; fi; }

hr
echo -e "  ${CYAN}Project Nomad — Demo Installer${NC}"
echo -e "  Nomad: ${GREEN}$NOMAD_VERSION${NC}    Mode: ${GREEN}SAN${NC}+${GREEN}Docker${NC}    Dry-run: ${DRY_RUN}"
hr

# ---- Step 0: installer prerequisites (mirrors check_installer_prerequisites)
step "Checking installer prerequisites (git, curl, tar, unzip)"
missing=()
for t in git curl tar unzip; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
[ ${#missing[@]} -eq 0 ] || fail "missing prerequisites: ${missing[*]}"
ok "ok"

# ---- Step 1: cd + source existing .env (mirrors main()) ---------------
cd "$PROJECT_DIR"
if [ -f "$ENV_FILE" ]; then
    set -a; source "$ENV_FILE"; set +a
    info ".env sourced (existing values will be honoured as installer defaults)"
fi

# ---- Step 2: pin Nomad to the requested tag (the demo-specific bit) ---
step "Pin Nomad to $NOMAD_VERSION"
run_cmd git fetch --tags origin >/dev/null
git rev-parse --verify "$NOMAD_VERSION" >/dev/null 2>&1 \
    || fail "tag $NOMAD_VERSION not found on origin"
current_tag=$(git describe --tags --exact-match 2>/dev/null || echo "")
if [ "$current_tag" = "$NOMAD_VERSION" ]; then
    info "already on $NOMAD_VERSION"
else
    run_cmd git checkout "$NOMAD_VERSION"
    ok "checked out $NOMAD_VERSION"
fi

# ---- Step 3: set deployment + infra (mirrors step1/step2) -------------
NOMAD_DEPLOYMENT_MODE="SAN"
NOMAD_INFRA="docker"
FIRESTARR_INFRA="docker"
FIRESTARR_EXECUTION_MODE="docker"

# ---- Step 4: paths + ports + hostname (mirrors step3 defaults) --------
# All env-or-default, identical to what the menu installer's prompts use.
FIRESTARR_DOWNLOAD_DIR="${FIRESTARR_DOWNLOAD_DIR:-$HOME/Downloads}"
is_placeholder_value() {
    # True when a value is one of OUR shipped placeholders rather than something
    # an operator chose (#343).
    #
    # .env.example ships non-empty placeholders, and the installer copies it to
    # .env before writing any key. The #292 rule ("never overwrite an existing
    # non-empty value") could not tell the two apart, so it preserved the
    # placeholder and discarded the answer given at the prompt. 5.5 GB of fuel
    # rasters landed in a literal /absolute/path/to/firestarr_data.
    #
    # Anchored patterns only: a genuine path like /home/yourname/data or an
    # agency id like changeme-inc must NOT be mistaken for a placeholder.
    local value="$1"

    case "$value" in
        /absolute/path/to/*)      return 0 ;;
        /path/to/*)               return 0 ;;
        your-*)                   return 0 ;;
        changeme|CHANGEME)        return 0 ;;
        yourdomain.com|example.com) return 0 ;;
        xxx|XXX|TODO|TBD)         return 0 ;;
    esac

    return 1
}

FIRESTARR_DATASET_PATH="${FIRESTARR_DATASET_PATH:-$HOME/firestarr_data}"
# #561: this script sources .env, which was copied from .env.example and ships this
# key NON-EMPTY, so the :- fallback above cannot fire and the shipped placeholder is
# inherited silently -- there is no prompt here to notice it. NOMAD_DATA_PATH is
# derived from it on the next line, so the check belongs before that, which is why
# is_placeholder_value is defined above rather than further down.
if is_placeholder_value "$FIRESTARR_DATASET_PATH"; then
    FIRESTARR_DATASET_PATH="$HOME/firestarr_data"
fi
SIMS_OUTPUT_PATH="$FIRESTARR_DATASET_PATH/sims"
NOMAD_DATA_PATH="${NOMAD_DATA_PATH:-$FIRESTARR_DATASET_PATH}"
NOMAD_FRONTEND_HOST_PORT="${NOMAD_FRONTEND_HOST_PORT:-3901}"
NOMAD_BACKEND_HOST_PORT="${NOMAD_BACKEND_HOST_PORT:-4901}"
NOMAD_SERVER_HOSTNAME="${NOMAD_SERVER_HOSTNAME:-$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)}"
# IANA zone used to stamp local timestamps in the usage log. REQUIRED by the
# backend - it will not start without it. The demo install is non-interactive,
# so this comes from the environment or falls back to Mountain time.
NOMAD_HOME_TIMEZONE="${NOMAD_HOME_TIMEZONE:-America/Edmonton}"
DATASET_INSTALL_MODE="download"

info "FIRESTARR_DATASET_PATH = $FIRESTARR_DATASET_PATH"
info "NOMAD_DATA_PATH        = $NOMAD_DATA_PATH"
info "NOMAD_FRONTEND_HOST_PORT = $NOMAD_FRONTEND_HOST_PORT"
info "NOMAD_BACKEND_HOST_PORT  = $NOMAD_BACKEND_HOST_PORT"
info "NOMAD_SERVER_HOSTNAME    = $NOMAD_SERVER_HOSTNAME"

# ---- Step 5: validate prerequisites (docker only) ---------------------
step "Validating docker prerequisites"
command -v docker >/dev/null      || fail "docker not on PATH"
docker compose version >/dev/null || fail "docker compose v2 required"
ok "docker + compose ok"

# ---- Step 6: resolve FIRESTARR_IMAGE (mirrors detect_architecture +
# configure_firestarr_image, accepting the recommended/option-1 choice
# non-interactively)
step "Resolve FireSTARR image (matches main installer's recommended)"
arch=$(uname -m)
if [ -f /proc/cpuinfo ] && grep -qE '\bavx2\b' /proc/cpuinfo; then HAS_AVX2=true; HAS_AVX=true
elif [ -f /proc/cpuinfo ] && grep -qE '\bavx\b' /proc/cpuinfo; then HAS_AVX2=false; HAS_AVX=true
else HAS_AVX2=false; HAS_AVX=false
fi
case "$arch" in
    arm64|aarch64) FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG_ARM64")" ;;
    x86_64)
        [ "$HAS_AVX" = true ] || fail "CPU lacks AVX — FireSTARR cannot run"
        FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")" ;;
    *) FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")" ;;
esac
# Confirm it resolves BEFORE writing it into .env (#326, #529): a reference that
# cannot be pulled produces a clean install and then a dead model run.
verify_firestarr_image "$FIRESTARR_IMAGE" || fail "FireSTARR image does not resolve: $FIRESTARR_IMAGE"

ok "FIRESTARR_IMAGE = $FIRESTARR_IMAGE"

# ---- Step 7: generate_env_file (line-for-line equivalent) -------------
step "Writing .env (in place, preserves unrelated keys)"


# COMPOSE_PROJECT_NAME is REQUIRED in docker mode and has NO default (#570).
# A shared default is the bug, not a convenience: two deployments that never set
# the key carried the same container label, and one deployment's startup sweep
# removed the other deployment's RUNNING container. So the name is ASKED FOR.
#
# On an upgrade the stack is ALREADY running under a name, usually its folder
# name, because that is what Compose derives when nothing is set. That name is
# read from `docker compose ls`, SHOWN, and confirmed. Adopting the wrong name
# is worse than leaving the key unset: the sweep would then hunt containers
# under a name this deployment never used, and could match one that did.
#
# Echoes the chosen name and returns 0. Echoes nothing and returns 1 when no
# name was chosen. EOF IS NOT CONSENT, and `read` is what makes that
# expressible: it fails at EOF but succeeds on an empty line, so "Enter accepts
# the shown default" and "no answer writes nothing" stay two different things.
prompt_compose_project_name() {
    local env_file="${1:-}"
    local ls_out="" detected="" count=0 reply=""

    if command -v docker >/dev/null 2>&1; then
        ls_out="$(docker compose ls 2>/dev/null)" || ls_out=""
    fi
    if [ -n "$ls_out" ]; then
        count="$(printf '%s\n' "$ls_out" | awk 'NR>1 && NF>0 {print $1}' | grep -c . || true)"
        # Exactly one candidate is a default worth offering. Several is not: with
        # more than one project on the daemon there is no safe guess, so ask bare.
        if [ "$count" = "1" ]; then
            detected="$(printf '%s\n' "$ls_out" | awk 'NR>1 && NF>0 {print $1; exit}')"
        fi
    fi

    if [ -n "$detected" ]; then
        printf '  Compose project name [%s]: ' "$detected" >&2
    else
        printf '  Compose project name (required, no default): ' >&2
    fi

    if ! IFS= read -r reply; then
        return 1
    fi
    reply="$(printf '%s' "$reply" | tr -d '[:space:]')"
    if [ -n "$reply" ]; then
        printf '%s\n' "$reply"
        return 0
    fi
    if [ -n "$detected" ]; then
        printf '%s\n' "$detected"
        return 0
    fi
    return 1
}

update_env_value() {
    local key="$1"
    local value="$2"
    local existing_value

    if [ "$DRY_RUN" = true ]; then
        dry "Would set $key=$value"
        return 0
    fi

    # Preserve an existing, non-empty value — never overwrite a user's .env.
    # (#292 demo lesson: the installer clobbered a manually-set host port on
    # re-run, which broke the Cloudflare tunnel. Set-if-absent only.)
    #
    # EXCEPT a placeholder we shipped ourselves (#343): that is not an operator
    # value, and preserving it silently discards the answer they just gave.
    #
    # Ported from install_nomad_setup.sh for #336. The fix had been applied to
    # one copy of this wizard and not the others, so the outage it was written
    # for stayed reachable through whichever script someone happened to run.
    # #334 tracks removing the duplication; until then every copy carries it.
    if grep -qE "^${key}=.+" "$ENV_FILE" 2>/dev/null; then
        existing_value="$(grep -m1 -E "^${key}=" "$ENV_FILE" | cut -d= -f2-)"

        if is_placeholder_value "$existing_value"; then
            warn "Replacing placeholder ${key}=${existing_value}"
        else
            info "Keeping existing ${key} (not overwriting)"
            return 0
        fi
    fi

    if grep -qE "^${key}=" "$ENV_FILE" 2>/dev/null; then
        # Present but empty -> fill in the value
        if [[ "$OSTYPE" == "darwin"* ]]; then
            sed -i '' "s|^${key}=.*|${key}=${value}|" "$ENV_FILE"
        else
            sed -i "s|^${key}=.*|${key}=${value}|" "$ENV_FILE"
        fi
    elif grep -qE "^#.*${key}=" "$ENV_FILE" 2>/dev/null; then
        # Uncomment and set
        if [[ "$OSTYPE" == "darwin"* ]]; then
            sed -i '' "s|^#.*${key}=.*|${key}=${value}|" "$ENV_FILE"
        else
            sed -i "s|^#.*${key}=.*|${key}=${value}|" "$ENV_FILE"
        fi
    else
        # Append
        echo "${key}=${value}" >> "$ENV_FILE"
    fi
}

# Backup .env (same convention as main installer)
if [ -f "$ENV_FILE" ]; then
    if [ "$DRY_RUN" = true ]; then dry "Would back up $ENV_FILE"; else
        cp "$ENV_FILE" "$ENV_FILE.backup.$(date +%Y%m%d_%H%M%S)"
        info "backed up .env"
    fi
elif [ -f "$ENV_EXAMPLE" ]; then
    if [ "$DRY_RUN" = true ]; then dry "Would seed .env from .env.example"; else
        cp "$ENV_EXAMPLE" "$ENV_FILE"
        info "seeded .env from .env.example"
    fi
else
    [ "$DRY_RUN" = true ] && dry "Would touch empty .env" || touch "$ENV_FILE"
fi

update_env_value "NOMAD_DEPLOYMENT_MODE"    "$NOMAD_DEPLOYMENT_MODE"
update_env_value "FIRESTARR_DATASET_PATH"   "$FIRESTARR_DATASET_PATH"
update_env_value "FIRESTARR_EXECUTION_MODE" "$FIRESTARR_EXECUTION_MODE"

# COMPOSE_PROJECT_NAME (#570): required in docker mode, asked for, never defaulted.
if [ "${FIRESTARR_EXECUTION_MODE:-docker}" = "docker" ]; then
    if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
        if ! COMPOSE_PROJECT_NAME="$(prompt_compose_project_name "$ENV_FILE")"; then
            echo "ERROR: COMPOSE_PROJECT_NAME is required in docker mode and no name was given." >&2
            echo "       The backend refuses to start without it." >&2
            exit 1
        fi
    fi
    update_env_value "COMPOSE_PROJECT_NAME"    "$COMPOSE_PROJECT_NAME"
fi
update_env_value "NOMAD_DATA_PATH"          "$NOMAD_DATA_PATH"
update_env_value "NOMAD_FRONTEND_HOST_PORT" "$NOMAD_FRONTEND_HOST_PORT"
update_env_value "NOMAD_BACKEND_HOST_PORT"  "$NOMAD_BACKEND_HOST_PORT"
update_env_value "NOMAD_SERVER_HOSTNAME"    "$NOMAD_SERVER_HOSTNAME"
update_env_value "NOMAD_HOME_TIMEZONE"      "$NOMAD_HOME_TIMEZONE"
update_env_value "NOMAD_USAGE_LOG_PATH"     "/appl/data/usage/usage.jsonl"
update_env_value "NOMAD_USAGE_LOG_MAX_BYTES" "52428800"
update_env_value "VITE_API_BASE_URL"        "http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_BACKEND_HOST_PORT}"
update_env_value "VITE_API_PORT"            "$NOMAD_BACKEND_HOST_PORT"
update_env_value "FIRESTARR_IMAGE"          "$FIRESTARR_IMAGE"

# ---- Step 8: dataset install (idempotent via marker) ------------------
MARKER="$FIRESTARR_DATASET_PATH/.dataset_source"
# Prefer the year-picker index (the .env.example default since #322); fall back
# to a single fixed source if an operator has configured one instead. The
# marker only needs to be a stable identity for "what is installed".
SRC=$(grep -E '^FIRESTARR_DATASET_INDEX=' "$ENV_EXAMPLE" | head -1 | sed -E 's|^FIRESTARR_DATASET_INDEX=||')
[ -n "$SRC" ] || SRC=$(grep -E '^FIRESTARR_DATASET_SOURCE=' "$ENV_EXAMPLE" | head -1 | sed -E 's|^FIRESTARR_DATASET_SOURCE=||')
[ -n "$SRC" ] || fail "no FIRESTARR_DATASET_INDEX or FIRESTARR_DATASET_SOURCE in .env.example"

step "FireSTARR dataset (idempotent)"
need_dl=false
if [ ! -f "$MARKER" ]; then info "no marker — will install"; need_dl=true
elif [ "$(cat "$MARKER")" != "$SRC" ]; then info "marker differs from .env.example — will refresh"; need_dl=true
else info "marker matches current source — skipping"
fi

if [ "$need_dl" = true ]; then
    [ -x "$SCRIPT_DIR/install-firestarr-dataset.sh" ] \
        || fail "$SCRIPT_DIR/install-firestarr-dataset.sh missing"
    export FIRESTARR_DOWNLOAD_DIR
    run_cmd bash "$SCRIPT_DIR/install-firestarr-dataset.sh"
    if [ "$DRY_RUN" = false ]; then
        mkdir -p "$FIRESTARR_DATASET_PATH"
        printf '%s\n' "$SRC" > "$MARKER"
        ok "marker written: $MARKER"
    fi
fi

# ---- Step 9: ensure sims dir is writable (mirrors ensure_sims_writable)
step "Ensuring sims dir is writable"
if [ "$DRY_RUN" = true ]; then
    dry "Would mkdir -p $SIMS_OUTPUT_PATH && chmod 755"
else
    mkdir -p "$SIMS_OUTPUT_PATH"
    chmod 755 "$SIMS_OUTPUT_PATH"
    ok "$SIMS_OUTPUT_PATH"
fi

# ---- Step 10: build/pull docker images (mirrors install_all_docker §6)
step "docker compose build + pull firestarr-app"
run_cmd docker compose -f "$PROJECT_DIR/docker-compose.yaml" build
run_cmd docker compose -f "$PROJECT_DIR/docker-compose.yaml" pull firestarr-app

# ---- Done -------------------------------------------------------------
hr
ok "Demo install complete — stack NOT started"
echo "  Nomad version:           $NOMAD_VERSION"
echo "  FireSTARR image:         $FIRESTARR_IMAGE"
echo "  FireSTARR dataset path:  $FIRESTARR_DATASET_PATH"
echo "  NOMAD_DATA_PATH:         $NOMAD_DATA_PATH"
echo "  Frontend host port:      $NOMAD_FRONTEND_HOST_PORT"
echo "  Backend  host port:      $NOMAD_BACKEND_HOST_PORT"
echo "  Server hostname:         $NOMAD_SERVER_HOSTNAME"
echo
echo "To start: cd $PROJECT_DIR && docker compose up -d"
hr
