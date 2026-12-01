#!/bin/bash
#
# Project Nomad Setup Wizard
# Menu-driven installer supporting multiple deployment configurations
#
# Usage:
#   ./scripts/install_nomad_setup.sh [--dry-run]
#
# Options:
#   --dry-run    Show what would be done without making changes
#

set -e

# Installer version
INSTALLER_VERSION="2.1.1"

# FireSTARR image and binary source configuration
#
# Both architectures track `main-latest`, the house convention.
#
# x86_64 was temporarily pinned by digest to dodge the v0.9.12-alpha-2 x/y
# transpose regression (CWFMF/firestarr#17). That issue was closed fixed
# on 2026-05-28, and the pin was verified obsolete on 2026-08-05: v0.9.14
# (main-latest) produced byte-identical model output to the known-good
# v0.9.11 build on identical inputs — 47 simulations, all three days.
#
# The pinned digest had also stopped resolving in GHCR, so a fresh x86_64
# Docker install could not pull an engine at all and every model run failed
# with exit 1. Temporary pins need an expiry; this one outlived its cause by
# ten weeks.
#
# See: https://github.com/WISE-Developers/project_nomad/issues/184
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
# THE BINARY RELEASE TAG COMES FROM THE PIN, and there is no fallback.
#
# This used to default to `unstable-latest`. Measured 2026-12-01, that is a real
# GitHub release carrying ZERO assets, so every asset URL built from it returned
# 404 while the same three asset names under v0.9.29 returned 200. The default was
# not merely floating, it was BROKEN, and the only symptom was a download failing
# part-way through an install.
#
# The GIT tag carries a `v` prefix even though the IMAGE tag does not, so the pin
# records both spellings of the same version and the single-source test requires
# them to agree once the prefix is stripped.
FIRESTARR_BINARY_RELEASE_TAG="$(firestarr_pin_value FIRESTARR_BINARY_RELEASE_TAG)"
if [ -z "$FIRESTARR_BINARY_RELEASE_TAG" ]; then
    echo "REFUSED: FIRESTARR_BINARY_RELEASE_TAG is not set in the FireSTARR image pin." >&2
    echo "  file: $FIRESTARR_IMAGE_PIN" >&2
    echo "  expected a line of the form: FIRESTARR_BINARY_RELEASE_TAG=v0.9.29" >&2
    exit 1
fi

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
FIRESTARR_BINARY_RELEASE_REPO="https://github.com/CWFMF/firestarr/releases/download"
FIRESTARR_BINARY_ASSET_MACOS="firestarr-macos-arm64-clang-Release.tar.gz"
FIRESTARR_BINARY_ASSET_LINUX="firestarr-ubuntu-x64-gcc-Release.tar.gz"
FIRESTARR_BINARY_ASSET_WINDOWS="firestarr-windows-x64-cl-Release.zip"

# Script directory (for calling other scripts)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Configuration file
ENV_FILE="$PROJECT_DIR/.env"
ENV_EXAMPLE="$PROJECT_DIR/.env.example"

# Dry run mode
DRY_RUN=false

# Home time zone (#332)
#
# IANA zone used to stamp local timestamps in the usage log so they read as
# wall-clock time for the people on shift. The backend is fail-fast on this: it
# will not start if the key is missing or invalid, because the container's own
# clock is UTC and a fallback would record every local time silently wrong.
#
# An environment value pre-fills the answer; the operator can override it. With
# no tty the same default is taken silently, so a piped install cannot hang and
# cannot pick a different zone than an attended one would.
NOMAD_HOME_TIMEZONE="${NOMAD_HOME_TIMEZONE:-America/Edmonton}"

if [ -t 0 ] && [ "$DRY_RUN" != true ]; then
    echo ""
    echo "  Home time zone"
    echo "  Usage log entries are stamped with local wall-clock time using this zone."
    echo "  Use an IANA zone name, e.g. America/Edmonton, America/Winnipeg, America/Toronto."
    read -p "  Time zone [$NOMAD_HOME_TIMEZONE]: " _tz_reply
    if [ -n "$_tz_reply" ]; then
        NOMAD_HOME_TIMEZONE="$_tz_reply"
    fi
fi

# Validate here, so a typo fails next to the mistake rather than at first boot.
case "$NOMAD_HOME_TIMEZONE" in
    [+-]*)
        echo "ERROR: NOMAD_HOME_TIMEZONE is \"$NOMAD_HOME_TIMEZONE\", a fixed UTC offset." >&2
        echo "       A fixed offset cannot observe DST. Use an IANA zone name," >&2
        echo "       for example America/Edmonton." >&2
        exit 1
        ;;
    */*) ;;
    *)
        echo "ERROR: NOMAD_HOME_TIMEZONE is \"$NOMAD_HOME_TIMEZONE\", which is not an" >&2
        echo "       IANA zone name. Expected Area/Location, for example America/Edmonton." >&2
        exit 1
        ;;
esac

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--dry-run]"
            echo ""
            echo "Options:"
            echo "  --dry-run    Show what would be done without making changes"
            echo ""
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
NC='\033[0m' # No Color

# ============================================
# Print Functions
# ============================================

print_header() {
    echo -e "${BLUE}"
    echo "╔════════════════════════════════════════════════════════════╗"
    echo "║           Project Nomad Setup Wizard v${INSTALLER_VERSION}                ║"
    echo "║                 Fire Modeling System                       ║"
    if [ "$DRY_RUN" = true ]; then
    echo "║                    [DRY RUN MODE]                          ║"
    fi
    echo "╚════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
}

print_step() {
    echo -e "${GREEN}▶${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
}

print_error() {
    echo -e "${RED}✖${NC} $1"
}

print_success() {
    echo -e "${GREEN}✔${NC} $1"
}

print_info() {
    echo -e "${CYAN}ℹ${NC} $1"
}

print_dry_run() {
    echo -e "${MAGENTA}[DRY RUN]${NC} $1"
}

# Execute or print based on dry-run mode
run_cmd() {
    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would run: $*"
        return 0
    else
        "$@"
    fi
}

# ============================================
# Menu Functions
# ============================================

display_menu() {
    local title="$1"
    shift
    local options=("$@")

    echo ""
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              $title${NC}"
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo ""
}

get_selection() {
    local max="$1"
    local default="$2"
    local choice

    while true; do
        read -p "Select an option [1-$max] (default: $default): " choice
        choice="${choice:-$default}"

        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$max" ]; then
            echo "$choice"
            return 0
        fi
        print_warning "Invalid selection. Please enter 1-$max."
    done
}

# ============================================
# Early Prerequisite Checks (fail fast)
# ============================================

# Check and install basic tools the installer itself needs
# This runs FIRST, before any menus, to avoid mid-install failures
check_installer_prerequisites() {
    print_step "Checking installer prerequisites..."

    # Tools the installer script itself needs
    local required_tools=(git curl tar unzip)
    local missing_tools=()

    for tool in "${required_tools[@]}"; do
        if ! command -v "$tool" &> /dev/null; then
            missing_tools+=("$tool")
        fi
    done

    if [ ${#missing_tools[@]} -eq 0 ]; then
        print_success "All installer prerequisites available"
        return 0
    fi

    # Try to auto-install on Linux
    if [[ "$OSTYPE" == "linux"* ]]; then
        print_step "Installing missing tools: ${missing_tools[*]}..."
        if sudo apt update -qq && sudo apt install -y -qq "${missing_tools[@]}"; then
            print_success "Installed: ${missing_tools[*]}"
            return 0
        else
            print_error "Failed to install: ${missing_tools[*]}"
        fi
    fi

    # macOS or failed Linux install - report what's missing
    if [[ "$OSTYPE" == "darwin"* ]]; then
        print_error "Missing tools: ${missing_tools[*]}"
        echo ""
        echo "    Install with: brew install ${missing_tools[*]}"
        echo ""
    fi

    exit 1
}

# Comprehensive dependency check for metal mode - checks EVERYTHING at once
check_metal_deps_early() {
    local missing=()
    local warnings=()

    # Node.js
    if ! command -v node &> /dev/null; then
        missing+=("node (Node.js >= 20)")
    else
        local node_major
        node_major=$(node -v 2>/dev/null | sed 's/v//' | cut -d. -f1)
        if [ -z "$node_major" ] || [ "$node_major" -lt 20 ]; then
            missing+=("node >= 20 (found: $(node -v 2>/dev/null || echo 'unknown'))")
        fi
    fi

    # npm
    if ! command -v npm &> /dev/null; then
        missing+=("npm")
    fi

    # NOTE: GDAL not required - FireSTARR bundles its own GDAL/PROJ

    # sqlite3 (for SAN mode database)
    if ! command -v sqlite3 &> /dev/null; then
        if [[ "$OSTYPE" == "linux"* ]]; then
            # Auto-install sqlite3 on Linux
            sudo apt install -y -qq sqlite3 2>/dev/null || missing+=("sqlite3")
        else
            missing+=("sqlite3")
        fi
    fi

    # Linux-specific: the host must satisfy the native-addon floors (#336).
    # Both floors come from gdal-async's prebuild for THIS architecture, and both are
    # checked — a host can clear glibc and still die at require() on libstdc++.
    if [[ "$OSTYPE" == "linux"* ]]; then
        resolve_native_floors

        local glibc_version glibcxx_version
        glibc_version=$(host_glibc_version)
        if [ -n "$glibc_version" ] && version_lt "$glibc_version" "$REQUIRED_GLIBC"; then
            missing+=("glibc >= $REQUIRED_GLIBC (found: $glibc_version) - required by gdal-async's $(uname -m) prebuild")
        fi

        glibcxx_version=$(host_max_glibcxx)
        if [ -n "$glibcxx_version" ] && version_lt "$glibcxx_version" "$REQUIRED_GLIBCXX"; then
            missing+=("libstdc++ with GLIBCXX_$REQUIRED_GLIBCXX (found: GLIBCXX_$glibcxx_version) - required by gdal-async's $(uname -m) prebuild")
        fi

        # NOTE: FireSTARR is statically linked - no libproj/libtiff needed, and it
        # contributes nothing to the floors above (measured: 0 NEEDED entries, 0
        # versioned GLIBC_ symbols, no .interp section).
    fi

    # Report all missing deps at once
    if [ ${#missing[@]} -gt 0 ]; then
        echo ""
        print_error "Missing dependencies for metal mode:"
        echo ""
        for dep in "${missing[@]}"; do
            echo "    ✖ $dep"
        done
        echo ""

        if [[ "$OSTYPE" == "linux"* ]]; then
            echo "    Install on Ubuntu/Debian:"
            echo "        sudo apt install sqlite3"
            echo "        # Node.js >= 20 requires NodeSource (apt has v18):"
            echo "        curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -"
            echo "        sudo apt install -y nodejs"
            echo ""
        elif [[ "$OSTYPE" == "darwin"* ]]; then
            echo "    Install on macOS:"
            echo "        brew install node sqlite3"
            echo ""
        fi

        return 1
    fi

    return 0
}

# Resolve the host floors the metal path must satisfy (#336).
#
# These come from gdal-async's PREBUILT native addon, which is what metal mode actually
# installs: its package.json runs `node-pre-gyp install --fallback-to-build`, the prebuild
# exists for Nomad's ABI, and it is bit-for-bit the artifact inside the published image
# (identical sha256). They do NOT come from FireSTARR, which is statically linked and
# imposes no floor at all — 0 NEEDED entries, 0 versioned GLIBC_ symbols, no .interp.
#
# Six minor versions separate the two prebuilds, so one number cannot serve both:
#   x86_64   GLIBC 2.29   GLIBCXX 3.4.26
#   aarch64  GLIBC 2.35   GLIBCXX 3.4.30
#
# Measurements and their controls: Documentation/plans/336-glibc-floor.md (sage_workspace).
# If a gdal-async bump moves these, scripts/__tests__/glibc_floor_matches_measurement.test.sh
# is what fails.
resolve_native_floors() {
    case "$(uname -m)" in
        aarch64|arm64)
            REQUIRED_GLIBC="2.35"
            REQUIRED_GLIBCXX="3.4.30"
            ;;
        *)
            REQUIRED_GLIBC="2.29"
            REQUIRED_GLIBCXX="3.4.26"
            ;;
    esac
}

# The host's glibc, or empty if it cannot be read. Empty means UNKNOWN, never OK —
# callers must treat it as "no answer" rather than as a pass.
host_glibc_version() {
    ldd --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+$'
}

# The highest GLIBCXX_ version the host's libstdc++ actually exports. `strings` is absent
# from some base images, so this reads the symbols with grep -a instead — using a tool that
# is not installed returns empty, and an empty result here is indistinguishable from a
# library exporting nothing.
host_max_glibcxx() {
    local so
    for so in /usr/lib/x86_64-linux-gnu/libstdc++.so.6 \
              /usr/lib/aarch64-linux-gnu/libstdc++.so.6 \
              /usr/lib64/libstdc++.so.6; do
        [ -f "$so" ] || continue
        grep -aoE 'GLIBCXX_[0-9]+\.[0-9]+\.[0-9]+' "$so" 2>/dev/null \
            | sed 's/GLIBCXX_//' \
            | sort -t. -k1,1n -k2,2n -k3,3n \
            | tail -1
        return 0
    done
}

# version_lt A B -> true when dotted-numeric A is strictly below B.
# Field-wise numeric sort, because `sort -V` is not available everywhere and a
# lexicographic compare puts 3.4.9 above 3.4.26.
version_lt() {
    [ "$1" = "$2" ] && return 1
    local lowest
    lowest=$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)
    [ "$lowest" = "$1" ]
}

# ============================================
# CSF detection (#400)
# ============================================
#
# CSF (ConfigServer Security & Firewall) deletes Docker's iptables chains
# whenever it rebuilds its ruleset. Nothing looks broken until the next container
# start, because a 127.0.0.1 publish goes through docker-proxy and never touches
# the DOCKER chain. It took the CIFFC demo down, days after the chains vanished
# (#392).
#
# CSF is common on cPanel/WHM-style VPS hosting, which is plausibly what a
# self-hosting agency reaches for. The symptom -- a container that starts with
# nothing listening, or a deploy that fails having worked last week -- points
# nowhere near the firewall.
#
# WARN ONLY, per the decision on #400. This writes nothing: modifying a security
# tool the installer does not own, on someone else's host, is a bigger commitment
# than an install script should make, and would have to be idempotent and
# reversible to be safe. The operator is told what to change and where it is
# documented.

# Is CSF installed? Takes the config path so it is testable.
csf_present() {
    local csf_conf="${1:-/etc/csf/csf.conf}"

    [ -f "$csf_conf" ] && return 0
    command -v csf >/dev/null 2>&1 && return 0
    return 1
}

# Warn if CSF is present. ALWAYS returns 0 -- a host without CSF is the normal
# case and must not see anything, and a host with CSF must not have its install
# blocked over a firewall interaction it can fix afterwards.
check_csf_early() {
    local csf_conf="${1:-/etc/csf/csf.conf}"

    csf_present "$csf_conf" || return 0

    print_warning "CSF firewall detected — it will break Docker networking unless configured"
    echo ""
    echo "    CSF deletes Docker's iptables chains when it rebuilds its ruleset."
    echo "    Nothing appears wrong until the next container start, because a"
    echo "    127.0.0.1 publish goes through docker-proxy and never touches the"
    echo "    DOCKER chain. This has taken a production Nomad deployment down."
    echo ""
    echo "    Three changes are needed, and all three matter:"
    echo ""
    echo "      1. In $csf_conf:"
    echo "           DOCKER = \"1\""
    echo "           DOCKER_NETWORK4 = \"172.16.0.0/12\""
    echo "         Covers 'csf -r' and lfd's own rebuilds."
    echo ""
    echo "      2. A csf.service systemd drop-in that restarts docker afterwards."
    echo "         'systemctl restart csf' deletes the chains even with DOCKER=1."
    echo ""
    echo "      3. Nothing to do — scripts/deploy.sh already refuses to deploy"
    echo "         when the DOCKER chain is missing, rather than tearing down a"
    echo "         working container it cannot bring back."
    echo ""
    echo "    Full write-up, including how to verify it actually held:"
    echo "      Documentation/Nomad/deploying-behind-csf.md"
    echo ""
    echo "    Verify by STARTING A CONTAINER after both 'csf -r' and"
    echo "    'systemctl restart csf', across at least two lfd sweeps."
    echo "    Inspecting the chain once is how this was first declared fixed"
    echo "    when it was not."
    echo ""

    return 0
}

# NOTE: FireSTARR binary is fully self-contained (statically linked)
# No external library dependencies beyond base system (libc, libstdc++, libgcc_s)

# ============================================
# Step 1: Deployment Mode
# ============================================

step1_deployment_mode() {
    display_menu "Step 1: Deployment Mode"

    echo -e "    ${GREEN}1) SAN (Stand Alone Nomad)${NC}"
    echo "       Complete self-contained deployment"
    echo "       - SQLite database (no external DB required)"
    echo "       - Simple username-based authentication"
    echo "       - Ideal for: single users, demonstrations, field deployments"
    echo ""
    echo -e "    ${CYAN}2) ACN (Agency Centric Nomad)${NC}"
    echo "       Integrates into existing agency infrastructure"
    echo "       - PostgreSQL, MySQL, SQL Server, or Oracle database"
    echo "       - OIDC or SAML authentication with your identity provider"
    echo "       - Ideal for: agency deployments, multi-user environments"
    echo ""

    local choice
    choice=$(get_selection 2 1)

    case $choice in
        1)
            NOMAD_DEPLOYMENT_MODE="SAN"
            print_success "Selected: SAN (Stand Alone Nomad)"
            ;;
        2)
            NOMAD_DEPLOYMENT_MODE="ACN"
            print_success "Selected: ACN (Agency Centric Nomad)"
            ;;
    esac
}

# ============================================
# Step 2: Infrastructure Choice
# ============================================

step2_infrastructure() {
    display_menu "Step 2: Infrastructure"

    echo -e "    ${GREEN}1) Docker (Recommended)${NC}"
    echo "       Everything runs in containers"
    echo "       - Easiest setup, consistent across platforms"
    echo "       - Requires: Docker Desktop or Docker Engine"
    echo ""
    echo -e "    ${YELLOW}2) Metal${NC}"
    echo "       Everything runs natively on host"
    echo "       - Maximum performance, no containerization overhead"
    echo "       - Requires: Node.js >= 20, GDAL libraries, FireSTARR binary"
    echo ""

    local choice
    choice=$(get_selection 2 1)

    case $choice in
        1)
            NOMAD_INFRA="docker"
            FIRESTARR_INFRA="docker"
            FIRESTARR_EXECUTION_MODE="docker"
            print_success "Selected: Docker"
            # Only relevant to the Docker path — CSF deletes Docker's iptables
            # chains, which cannot affect a metal install (#400).
            check_csf_early
            ;;
        2)
            # Check ALL metal dependencies at once - fail fast with complete list
            if ! check_metal_deps_early; then
                echo ""
                print_error "Cannot proceed with metal mode - missing dependencies"
                echo ""
                echo "    Options:"
                echo "      1. Install the missing dependencies and re-run installer"
                echo "      2. Re-run installer and choose Docker mode instead"
                echo ""
                exit 1
            fi
            NOMAD_INFRA="metal"
            FIRESTARR_INFRA="metal"
            FIRESTARR_EXECUTION_MODE="binary"
            print_success "Selected: Metal - all dependencies satisfied"
            ;;
    esac
}

# ============================================
# Dataset Configuration
# ============================================

# Prompt user for dataset source - use existing or download new
prompt_dataset_source() {
    # Index mode: FIRESTARR_DATASET_INDEX names a dataset index, so the source
    # is already decided and install-firestarr-dataset.sh's year picker chooses
    # which year(s) to install. Skip the source menu - asking here would prompt
    # the user for a source twice. The path prompts below still run: the year
    # picker never asks where the archives land, and install-firestarr-dataset.sh
    # exits 1 without FIRESTARR_DATASET_PATH.
    if [ -n "${FIRESTARR_DATASET_INDEX:-}" ]; then
        echo -e "${CYAN}FireSTARR Dataset${NC}"
        echo "    Source is configured by dataset index:"
        echo "      $FIRESTARR_DATASET_INDEX"
        echo "    You'll choose which fuel year(s) to install during setup."
        echo ""
        prompt_new_dataset_path
        DATASET_INSTALL_MODE="download"
        return
    fi

    echo -e "${CYAN}FireSTARR Dataset${NC}"
    echo "    The dataset includes fuel grids and DEM data (about 3 GB per fuel year)."
    echo ""
    echo -e "    ${GREEN}1) Use existing dataset${NC}"
    echo "       Point to an already-installed FireSTARR dataset"
    echo ""
    echo -e "    ${GREEN}2) Download dataset${NC}"
    echo "       Download the dataset during installation"
    echo ""
    echo -e "    ${YELLOW}3) Skip for now${NC}"
    echo "       Configure dataset location later"
    echo ""

    local choice
    read -p "Select an option [1-3] (default: 2): " choice
    choice="${choice:-2}"

    case "$choice" in
        1)
            # Use existing dataset
            prompt_existing_dataset
            ;;
        2)
            # Download new - just get the target path
            prompt_new_dataset_path
            DATASET_INSTALL_MODE="download"
            ;;
        3)
            # Skip - use default path but don't download
            # #561: .env.example ships this key NON-EMPTY and the installer sources .env before the
            # wizard runs, so the :- fallback below is dead code and the operator would be OFFERED
            # our own placeholder. The predicate already existed; it was only ever asked at write
            # time (#343). Asked here too, a placeholder reads as ABSENT, exactly as #343 intended.
            local default_dataset="${FIRESTARR_DATASET_PATH:-$HOME/firestarr_data}"
            if is_placeholder_value "$default_dataset"; then
                default_dataset="$HOME/firestarr_data"
            fi
            FIRESTARR_DATASET_PATH="$default_dataset"
            DATASET_INSTALL_MODE="skip"
            print_info "Skipping dataset configuration - you'll need to set this up later"
            ;;
        *)
            prompt_new_dataset_path
            DATASET_INSTALL_MODE="download"
            ;;
    esac
}

# Option 1: Use existing dataset
prompt_existing_dataset() {
    echo ""
    echo -e "${CYAN}Existing Dataset Location${NC}"
    echo "    Point to a directory containing the FireSTARR dataset."
    echo "    Expected structure: {path}/generated/grid/100m/"
    echo ""

    # #561: .env.example ships this key NON-EMPTY and the installer sources .env before the
    # wizard runs, so the :- fallback below is dead code and the operator would be OFFERED
    # our own placeholder. The predicate already existed; it was only ever asked at write
    # time (#343). Asked here too, a placeholder reads as ABSENT, exactly as #343 intended.
    local default_dataset="${FIRESTARR_DATASET_PATH:-$HOME/firestarr_data}"
    if is_placeholder_value "$default_dataset"; then
        default_dataset="$HOME/firestarr_data"
    fi
    read -p "Dataset path [$default_dataset]: " input_dataset
    input_dataset="${input_dataset:-$default_dataset}"

    # Expand ~ if present
    input_dataset="${input_dataset/#\~/$HOME}"

    # Convert to absolute path
    if [[ ! "$input_dataset" = /* ]]; then
        input_dataset="$(pwd)/$input_dataset"
    fi

    # Validate dataset exists
    if [ -d "$input_dataset/generated/grid" ]; then
        print_success "Dataset found: $input_dataset"
        FIRESTARR_DATASET_PATH="$input_dataset"
        DATASET_INSTALL_MODE="existing"
    else
        print_warning "Dataset structure not found at: $input_dataset"
        echo "    Expected: $input_dataset/generated/grid/"
        echo ""
        read -p "Use this path anyway and download later? [Y/n] " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Nn]$ ]]; then
            FIRESTARR_DATASET_PATH="$input_dataset"
            DATASET_INSTALL_MODE="download"
        else
            # Recurse to let them try again
            prompt_dataset_source
            return
        fi
    fi
}

# Option 2: Download new dataset - get download folder and install path
prompt_new_dataset_path() {
    echo ""
    echo -e "${CYAN}Dataset Archive Download Folder${NC}"
    echo "    Where to save the downloaded archive files (about 3 GB per fuel year)."
    echo "    The archive is preserved for future reinstalls."
    echo ""

    local default_download="${FIRESTARR_DOWNLOAD_DIR:-$HOME/Downloads}"
    read -p "Download folder [$default_download]: " input_download
    input_download="${input_download:-$default_download}"

    # Expand ~ if present
    input_download="${input_download/#\~/$HOME}"

    # Convert to absolute path
    if [[ ! "$input_download" = /* ]]; then
        input_download="$(pwd)/$input_download"
    fi

    FIRESTARR_DOWNLOAD_DIR="$input_download"
    print_success "Archive will be downloaded to: $FIRESTARR_DOWNLOAD_DIR"

    echo ""
    echo -e "${CYAN}Dataset Install Location${NC}"
    echo "    Where to extract and install the dataset."
    echo ""

    # #561: .env.example ships this key NON-EMPTY and the installer sources .env before the
    # wizard runs, so the :- fallback below is dead code and the operator would be OFFERED
    # our own placeholder. The predicate already existed; it was only ever asked at write
    # time (#343). Asked here too, a placeholder reads as ABSENT, exactly as #343 intended.
    local default_dataset="${FIRESTARR_DATASET_PATH:-$HOME/firestarr_data}"
    if is_placeholder_value "$default_dataset"; then
        default_dataset="$HOME/firestarr_data"
    fi
    read -p "Install path [$default_dataset]: " input_dataset
    input_dataset="${input_dataset:-$default_dataset}"

    # Expand ~ if present
    input_dataset="${input_dataset/#\~/$HOME}"

    # Convert to absolute path
    if [[ ! "$input_dataset" = /* ]]; then
        input_dataset="$(pwd)/$input_dataset"
    fi

    FIRESTARR_DATASET_PATH="$input_dataset"
    print_success "Dataset will be installed to: $FIRESTARR_DATASET_PATH"
}

# ============================================
# Step 3: Path Configuration
# ============================================

step3_paths() {
    display_menu "Step 3: Path Configuration"

    # Dataset configuration
    prompt_dataset_source
    echo ""

    # Sims output (usually under dataset path)
    echo -e "${CYAN}Simulation Output Directory${NC}"
    echo "    Where FireSTARR writes simulation results."
    echo ""
    local default_sims="$FIRESTARR_DATASET_PATH/sims"
    read -p "Sims output [$default_sims]: " input_sims
    SIMS_OUTPUT_PATH="${input_sims:-$default_sims}"
    print_success "Sims output: $SIMS_OUTPUT_PATH"
    echo ""

    # Database location (SAN mode only)
    if [ "$NOMAD_DEPLOYMENT_MODE" = "SAN" ]; then
        echo -e "${CYAN}SQLite Database Location${NC}"
        echo "    Where the Nomad database file (nomad.db) will be stored."
        echo ""
        local default_db="$FIRESTARR_DATASET_PATH"
        read -p "Database location [$default_db]: " input_db
        NOMAD_DATA_PATH="${input_db:-$default_db}"
        print_success "Database location: $NOMAD_DATA_PATH/nomad.db"
        echo ""
    fi

    # Agency configuration (ACN mode only)
    if [ "$NOMAD_DEPLOYMENT_MODE" = "ACN" ]; then
        echo -e "${CYAN}Agency ID${NC}"
        echo "    Your agency's configuration folder name."
        echo "    Configuration will be loaded from: /configuration/{agency_id}/config.json"
        echo ""
        read -p "Agency ID [generic]: " input_agency
        NOMAD_AGENCY_ID="${input_agency:-generic}"
        print_success "Agency ID: $NOMAD_AGENCY_ID"
        echo ""

        echo -e "${CYAN}Database Configuration${NC}"
        echo "    ACN mode requires an external database."
        echo ""
        read -p "Database type (pg/mysql/mssql/oracledb) [pg]: " input_db_client
        NOMAD_DB_CLIENT="${input_db_client:-pg}"

        read -p "Database host [localhost]: " input_db_host
        NOMAD_DB_HOST="${input_db_host:-localhost}"

        local default_port="5432"
        case $NOMAD_DB_CLIENT in
            mysql|mysql2) default_port="3306" ;;
            mssql) default_port="1433" ;;
            oracledb) default_port="1521" ;;
        esac
        read -p "Database port [$default_port]: " input_db_port
        NOMAD_DB_PORT="${input_db_port:-$default_port}"

        read -p "Database name [nomad]: " input_db_name
        NOMAD_DB_NAME="${input_db_name:-nomad}"

        read -p "Database user [nomad]: " input_db_user
        NOMAD_DB_USER="${input_db_user:-nomad}"

        read -sp "Database password: " input_db_password
        echo ""
        NOMAD_DB_PASSWORD="$input_db_password"

        print_success "Database configured: $NOMAD_DB_CLIENT://$NOMAD_DB_HOST:$NOMAD_DB_PORT/$NOMAD_DB_NAME"
        echo ""
    fi

    # Port configuration (metal Nomad only)
    if [ "$NOMAD_INFRA" = "metal" ]; then
        echo -e "${CYAN}Server Port Configuration${NC}"
        echo "    Port for the Nomad server (serves both API and UI in production)."
        echo ""
        read -p "Server port [4901]: " input_port
        NOMAD_PORT="${input_port:-4901}"
        print_success "Server port: $NOMAD_PORT"
        echo ""

        echo -e "${CYAN}Server Hostname${NC}"
        echo "    The hostname or IP address users will use to access Nomad."
        echo "    For local-only access, use 'localhost'."
        echo "    For network access, use the server's IP or hostname."
        echo ""
        local detected_hostname
        detected_hostname=$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo "localhost")
        read -p "Server hostname [$detected_hostname]: " input_hostname
        NOMAD_SERVER_HOSTNAME="${input_hostname:-$detected_hostname}"
        print_success "Server hostname: $NOMAD_SERVER_HOSTNAME"
        echo ""
    fi

    # Port configuration (Docker Nomad)
    if [ "$NOMAD_INFRA" = "docker" ]; then
        echo -e "${CYAN}Docker Port Configuration${NC}"
        echo "    Host ports for accessing Nomad containers."
        echo ""
        read -p "Frontend port (web UI) [3901]: " input_frontend_port
        NOMAD_FRONTEND_HOST_PORT="${input_frontend_port:-3901}"
        print_success "Frontend port: $NOMAD_FRONTEND_HOST_PORT"
        echo ""
        read -p "Backend port (API) [4901]: " input_backend_port
        NOMAD_BACKEND_HOST_PORT="${input_backend_port:-4901}"
        print_success "Backend port: $NOMAD_BACKEND_HOST_PORT"
        echo ""

        echo -e "${CYAN}Server Hostname${NC}"
        echo "    The hostname or IP address users will use to access Nomad."
        echo "    For local development, use 'localhost'."
        echo "    For remote servers, use the server's domain or IP (e.g., myserver.com)."
        echo ""
        # Try to detect hostname
        local detected_hostname
        detected_hostname=$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo "localhost")
        read -p "Server hostname [$detected_hostname]: " input_hostname
        NOMAD_SERVER_HOSTNAME="${input_hostname:-$detected_hostname}"
        print_success "Server hostname: $NOMAD_SERVER_HOSTNAME"
        echo ""
    fi

    # FireSTARR binary source (metal FireSTARR only)
    if [ "$FIRESTARR_INFRA" = "metal" ]; then
        prompt_firestarr_binary_source
        echo ""
    fi
}

# ============================================
# GDAL Validation (for Nomad backend)
# ============================================

# Validate GDAL installation for metal mode
# The Nomad backend uses gdal-async npm package for contour generation
# which requires native GDAL libraries (gdal-bin, libgdal-dev)
validate_gdal() {
    print_step "Checking GDAL installation..."

    # Check if gdalinfo is available (indicates gdal-bin is installed)
    if ! command -v gdalinfo &> /dev/null; then
        print_error "GDAL is required but not installed"
        echo ""
        echo "    The Nomad backend requires GDAL for contour generation."
        echo "    (Note: This is separate from FireSTARR which bundles its own GDAL)"
        echo ""

        # Offer to install on supported platforms
        if [[ "$OSTYPE" == "linux"* ]]; then
            if command -v apt-get &> /dev/null; then
                echo "    Install with: sudo apt-get install gdal-bin libgdal-dev"
                echo ""
                read -p "Would you like to install GDAL now? [y/N]: " install_gdal
                if [[ "$install_gdal" =~ ^[Yy] ]]; then
                    print_step "Installing GDAL..."
                    if sudo apt-get update && sudo apt-get install -y gdal-bin libgdal-dev; then
                        print_success "GDAL installed successfully"
                        return 0
                    else
                        print_error "Failed to install GDAL"
                        return 1
                    fi
                fi
            else
                echo "    Install GDAL using your package manager (dnf, yum, pacman, etc.)"
            fi
        elif [[ "$OSTYPE" == "darwin"* ]]; then
            echo "    Install with Homebrew: brew install gdal"
        fi
        return 1
    fi

    # Get GDAL version
    local gdal_version
    gdal_version=$(gdalinfo --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)

    if [ -n "$gdal_version" ]; then
        local gdal_major
        gdal_major=$(echo "$gdal_version" | cut -d. -f1)

        # Require GDAL 3.x for gdal-async compatibility
        if [ "$gdal_major" -lt 3 ]; then
            print_warning "GDAL version $gdal_version is old (recommend >= 3.0)"
            echo "    The gdal-async npm package works best with GDAL 3.x"
            return 0  # Warning only, don't fail
        else
            print_success "GDAL $gdal_version available"
        fi
    else
        print_success "GDAL available (version unknown)"
    fi

    # Check for development headers (needed for npm install of gdal-async)
    if [[ "$OSTYPE" == "linux"* ]]; then
        if ! pkg-config --exists gdal 2>/dev/null; then
            print_warning "GDAL development headers may be missing"
            echo "    Install with: sudo apt-get install libgdal-dev"
            echo "    Required for building gdal-async npm package"
        fi
    fi

    return 0
}

# ============================================
# Disk Space Validation
# ============================================

# Check available disk space for a given path
# Args: $1 = path, $2 = required_gb, $3 = description
# Returns: 0 if sufficient, 1 if insufficient
check_disk_space() {
    local path="$1"
    local required_gb="$2"
    local description="${3:-this location}"

    # Find the mount point for this path (use parent if path doesn't exist yet)
    local check_path="$path"
    while [ ! -d "$check_path" ] && [ "$check_path" != "/" ]; do
        check_path=$(dirname "$check_path")
    done

    # Get available space in GB
    local available_kb available_gb
    if [[ "$OSTYPE" == "darwin"* ]]; then
        available_kb=$(df -k "$check_path" | tail -1 | awk '{print $4}')
    else
        available_kb=$(df -k "$check_path" | tail -1 | awk '{print $4}')
    fi
    available_gb=$((available_kb / 1024 / 1024))

    if [ "$available_gb" -lt "$required_gb" ]; then
        print_error "Insufficient disk space for $description"
        echo "    Path: $path"
        echo "    Available: ${available_gb}GB"
        echo "    Required: ${required_gb}GB"
        echo ""
        return 1
    else
        print_success "Disk space OK for $description (${available_gb}GB available, ${required_gb}GB needed)"
        return 0
    fi
}

# ============================================
# Prerequisite Validation
# ============================================

validate_prerequisites() {
    local errors=0

    print_step "Validating prerequisites for your configuration..."
    echo ""

    # Docker requirements
    if [ "$NOMAD_INFRA" = "docker" ] || [ "$FIRESTARR_INFRA" = "docker" ]; then
        if ! command -v docker &> /dev/null; then
            print_error "Docker is required but not installed"
            echo "    Install from: https://docs.docker.com/get-docker/"
            ((errors++))
        else
            # Check Docker version (minimum 20.10)
            local docker_version
            docker_version=$(docker --version | grep -oE '[0-9]+\.[0-9]+' | head -1)
            local docker_major docker_minor
            docker_major=$(echo "$docker_version" | cut -d. -f1)
            docker_minor=$(echo "$docker_version" | cut -d. -f2)

            if [ "$docker_major" -lt 20 ] || { [ "$docker_major" -eq 20 ] && [ "$docker_minor" -lt 10 ]; }; then
                print_error "Docker version $docker_version is too old (need >= 20.10)"
                echo "    Update Docker: https://docs.docker.com/engine/install/"
                ((errors++))
            else
                print_success "Docker $docker_version available"
            fi

            # Check Docker Compose
            if ! docker compose version &> /dev/null; then
                print_error "Docker Compose v2 is required but not available"
                echo "    Install: apt-get install docker-compose-plugin"
                echo "    Or: https://docs.docker.com/compose/install/"
                ((errors++))
            else
                local compose_version
                compose_version=$(docker compose version | grep -oE '[0-9]+\.[0-9]+' | head -1)
                local compose_major
                compose_major=$(echo "$compose_version" | cut -d. -f1)

                if [ "$compose_major" -lt 2 ]; then
                    print_error "Docker Compose v$compose_version is too old (need v2+)"
                    echo "    Install: apt-get install docker-compose-plugin"
                    ((errors++))
                else
                    print_success "Docker Compose v$compose_version available"
                fi
            fi
        fi
    fi

    # Node.js requirements (metal Nomad)
    if [ "$NOMAD_INFRA" = "metal" ]; then
        if ! command -v node &> /dev/null; then
            print_error "Node.js is required but not installed"
            echo "    Required version: >= 20.0.0"
            echo "    Install from: https://nodejs.org/"
            ((errors++))
        else
            local node_version
            node_version=$(node -v | sed 's/v//')
            local major_version
            major_version=$(echo "$node_version" | cut -d. -f1)
            if [ "$major_version" -lt 20 ]; then
                print_error "Node.js version $node_version is too old (need >= 20)"
                ((errors++))
            else
                print_success "Node.js $node_version available"
            fi
        fi

        # npm check
        if ! command -v npm &> /dev/null; then
            print_error "npm is required but not installed"
            ((errors++))
        else
            print_success "npm available"
        fi

        # GDAL check (required for Nomad backend contour generation)
        if ! validate_gdal; then
            ((errors++))
        fi
    fi

    # FireSTARR binary requirements (metal FireSTARR)
    if [ "$FIRESTARR_INFRA" = "metal" ]; then
        case "$FIRESTARR_INSTALL_MODE" in
            archive)
                if [[ "$FIRESTARR_ARCHIVE_SOURCE" =~ ^https?:// ]]; then
                    print_success "FireSTARR will be downloaded from URL"
                elif [ -f "$FIRESTARR_ARCHIVE_SOURCE" ]; then
                    print_success "FireSTARR archive found: $FIRESTARR_ARCHIVE_SOURCE"
                else
                    print_warning "FireSTARR archive not found: $FIRESTARR_ARCHIVE_SOURCE"
                fi
                print_info "Will install to: $FIRESTARR_INSTALL_DIR"
                ;;
            existing)
                if [ -n "$FIRESTARR_BINARY_PATH" ] && [ -x "$FIRESTARR_BINARY_PATH" ]; then
                    print_success "Existing FireSTARR binary: $FIRESTARR_BINARY_PATH"
                else
                    print_warning "FireSTARR binary not found or not executable: $FIRESTARR_BINARY_PATH"
                fi
                ;;
            skip|"")
                print_warning "FireSTARR binary not configured"
                echo "    You'll need to compile FireSTARR or download a pre-built binary"
                echo "    See: https://github.com/WISE-Developers/firestarr"
                ;;
        esac
    fi

    # Disk space validation
    echo ""
    print_step "Checking disk space..."

    # Check dataset path (need ~45GB for dataset)
    if [ -n "$FIRESTARR_DATASET_PATH" ] && [ "$DATASET_INSTALL_MODE" = "download" ]; then
        if ! check_disk_space "$FIRESTARR_DATASET_PATH" 45 "FireSTARR dataset"; then
            ((errors++))
        fi
    elif [ -n "$FIRESTARR_DATASET_PATH" ]; then
        # Existing dataset - just need space for sims (~5GB minimum)
        if ! check_disk_space "$FIRESTARR_DATASET_PATH" 5 "simulation outputs"; then
            ((errors++))
        fi
    fi

    # Check download directory if downloading to a DIFFERENT disk
    # (if same disk, the 45GB check above already covers the temporary archive space)
    if [ -n "$FIRESTARR_DOWNLOAD_DIR" ] && [ "$DATASET_INSTALL_MODE" = "download" ]; then
        # Ensure directories exist for mount comparison
        mkdir -p "$FIRESTARR_DOWNLOAD_DIR" 2>/dev/null
        mkdir -p "$FIRESTARR_DATASET_PATH" 2>/dev/null

        local dataset_mount download_mount
        dataset_mount=$(df "$FIRESTARR_DATASET_PATH" 2>/dev/null | tail -1 | awk '{print $1}')
        download_mount=$(df "$FIRESTARR_DOWNLOAD_DIR" 2>/dev/null | tail -1 | awk '{print $1}')

        # Only check download dir space if on different mount AND we got valid mount info
        if [ -n "$dataset_mount" ] && [ -n "$download_mount" ] && [ "$dataset_mount" != "$download_mount" ]; then
            if ! check_disk_space "$FIRESTARR_DOWNLOAD_DIR" 45 "dataset download"; then
                ((errors++))
            fi
        fi
    fi

    return $errors
}

# ============================================
# Architecture Detection (from install_nomad.sh)
# ============================================

is_colima() {
    if docker context show 2>/dev/null | grep -q "colima"; then
        return 0
    fi
    if docker info 2>/dev/null | grep -qi "colima"; then
        return 0
    fi
    return 1
}

has_avx2() {
    local arch
    arch=$(uname -m)

    if [ "$arch" = "x86_64" ]; then
        if [ -f /proc/cpuinfo ]; then
            if grep -q "avx2" /proc/cpuinfo; then
                return 0
            fi
        fi
        if command -v sysctl &> /dev/null; then
            if sysctl -n machdep.cpu.features 2>/dev/null | grep -qi "AVX2"; then
                return 0
            fi
            if sysctl -n machdep.cpu.leaf7_features 2>/dev/null | grep -qi "AVX2"; then
                return 0
            fi
        fi
        return 1
    fi
    return 1
}

has_avx() {
    local arch
    arch=$(uname -m)

    if [ "$arch" = "x86_64" ]; then
        if [ -f /proc/cpuinfo ]; then
            # Check for AVX (but not AVX2 specifically - just base AVX)
            if grep -qE '\bavx\b' /proc/cpuinfo; then
                return 0
            fi
        fi
        if command -v sysctl &> /dev/null; then
            if sysctl -n machdep.cpu.features 2>/dev/null | grep -qi "AVX"; then
                return 0
            fi
        fi
        return 1
    fi
    return 1
}

detect_architecture() {
    local arch
    arch=$(uname -m)
    local os
    os=$(uname -s)

    DETECTED_ARCH="$arch"
    DETECTED_OS="$os"
    DETECTED_COLIMA=false
    DETECTED_AVX2=false
    DETECTED_AVX=false
    DETECTED_QEMU=false

    if is_colima; then
        DETECTED_COLIMA=true
    fi

    if has_avx2; then
        DETECTED_AVX2=true
        DETECTED_AVX=true  # AVX2 implies AVX
    elif has_avx; then
        DETECTED_AVX=true
    fi

    # Detect QEMU virtual CPU
    if [ -f /proc/cpuinfo ] && grep -qi "QEMU" /proc/cpuinfo; then
        DETECTED_QEMU=true
    fi

    # Determine recommended image based on detection
    case "$arch" in
        arm64|aarch64)
            RECOMMENDED_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG_ARM64")"
            ;;
        x86_64)
            if [ "$DETECTED_AVX2" = true ] || [ "$DETECTED_AVX" = true ]; then
                RECOMMENDED_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")"
            else
                # No AVX - cannot run FireSTARR
                RECOMMENDED_IMAGE=""
            fi
            ;;
        *)
            RECOMMENDED_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")"
            ;;
    esac
}

configure_firestarr_image() {
    print_step "Detecting system architecture..."
    detect_architecture

    echo ""
    echo "    Operating System:  $DETECTED_OS"
    echo "    CPU Architecture:  $DETECTED_ARCH"
    echo "    AVX2 Support:      $([ "$DETECTED_AVX2" = true ] && echo "Yes" || echo "No")"
    echo "    AVX Support:       $([ "$DETECTED_AVX" = true ] && echo "Yes" || echo "No")"
    echo "    Docker via Colima: $([ "$DETECTED_COLIMA" = true ] && echo "Yes" || echo "No")"
    if [ "$DETECTED_QEMU" = true ]; then
    echo "    QEMU Virtual CPU:  Yes"
    fi
    echo ""

    # Check if CPU meets minimum requirements (AVX required for x86_64)
    if [ "$DETECTED_ARCH" = "x86_64" ] && [ "$DETECTED_AVX" = false ]; then
        print_error "CPU does not support AVX instructions"
        echo ""
        echo "    FireSTARR requires a CPU with AVX support (2011 or newer)."
        echo ""
        if [ "$DETECTED_QEMU" = true ]; then
            echo "    This appears to be a QEMU virtual machine with a basic CPU profile."
            echo "    To run FireSTARR, configure your VM with a CPU that supports AVX:"
            echo ""
            echo "    Option 1: Use host CPU passthrough (best performance)"
            echo "        -cpu host"
            echo ""
            echo "    Option 2: Use a specific CPU model with AVX"
            echo "        -cpu SandyBridge    (minimum for AVX)"
            echo "        -cpu Haswell        (recommended, includes AVX2)"
            echo ""
        else
            echo "    This CPU is too old to run FireSTARR."
            echo "    Consider running on newer hardware or a VM with AVX-capable CPU."
        fi
        return 1
    fi

    # Expand VERSION in recommended image
    local expanded_image
    expanded_image=$(eval echo "$RECOMMENDED_IMAGE")

    local image_x64
    local image_arm64
    image_x64="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")"
    image_arm64="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG_ARM64")"

    # Confirm the reference this host will actually pull resolves, before the install
    # reports success (#326, #529). Only the ref for THIS architecture is checked —
    # verifying the other one would fail on every single-arch registry and turn a
    # correct install into a refusal.
    case "$(uname -m)" in
        aarch64|arm64) _fs_ref="$image_arm64" ;;
        *)             _fs_ref="$image_x64" ;;
    esac
    verify_firestarr_image "$_fs_ref" || exit 1

    echo "Available FireSTARR images:"
    echo ""
    echo "    1) Recommended: $expanded_image"
    echo "    2) x86_64 (Linux/Windows):   $image_x64"
    echo "    3) ARM64 (Apple Silicon):    $image_arm64"
    echo "    4) Enter custom image"
    echo ""
    read -p "Select an option [1-4] (default: 1): " choice

    case "${choice:-1}" in
        1)
            FIRESTARR_IMAGE="$expanded_image"
            ;;
        2)
            FIRESTARR_IMAGE="$image_x64"
            ;;
        3)
            FIRESTARR_IMAGE="$image_arm64"
            ;;
        4)
            read -p "Enter custom image: " custom_image
            FIRESTARR_IMAGE="${custom_image:-$expanded_image}"
            ;;
        *)
            FIRESTARR_IMAGE="$expanded_image"
            ;;
    esac

    print_success "FireSTARR image: $FIRESTARR_IMAGE"
}

# ============================================
# FireSTARR Binary Installation (Metal Mode)
# ============================================

# Get platform string for binary naming (e.g., "arm64-macos", "x86_64-linux")
get_platform_string() {
    local arch os_name
    arch=$(uname -m)
    os_name=$(uname -s | tr '[:upper:]' '[:lower:]')

    # Normalize architecture names
    case "$arch" in
        arm64|aarch64) arch="arm64" ;;
        x86_64|amd64) arch="x86_64" ;;
    esac

    # Normalize OS names
    case "$os_name" in
        darwin) os_name="macos" ;;
    esac

    echo "${arch}-${os_name}"
}

# Get default FireSTARR binary URL for the current platform
# Returns the GitHub release URL for firestarr-latest
get_default_firestarr_url() {
    local arch os_name
    arch=$(uname -m)
    os_name=$(uname -s | tr '[:upper:]' '[:lower:]')

    local base_url="${FIRESTARR_BINARY_RELEASE_REPO}/${FIRESTARR_BINARY_RELEASE_TAG}"
    
    local asset_name=""

    case "$os_name" in
        darwin)
            asset_name="${FIRESTARR_BINARY_ASSET_MACOS}"
            ;;
        linux)
            asset_name="${FIRESTARR_BINARY_ASSET_LINUX}"
            ;;
        msys*|mingw*|cygwin*|windows*)
            asset_name="${FIRESTARR_BINARY_ASSET_WINDOWS}"
            ;;
        *)
            # Unknown OS - return empty
            echo ""
            return 1
            ;;
    esac

    echo "${base_url}/${asset_name}"
    return 0
}

# Prompt user for FireSTARR binary configuration
# Two options: use existing installation or install from archive
prompt_firestarr_binary_source() {
    local platform
    platform=$(get_platform_string)

    echo ""
    echo -e "${CYAN}FireSTARR Binary Configuration${NC}"
    echo "    Detected platform: $platform"
    echo ""
    echo -e "    ${GREEN}1) Use existing FireSTARR installation${NC}"
    echo "       Point to an already-installed FireSTARR binary"
    echo "       Note: Nomad will update settings.ini to use its dataset path"
    echo ""
    echo -e "    ${GREEN}2) Install FireSTARR for Nomad${NC}"
    echo "       Provide a distribution archive (.zip) to install"
    echo "       Nomad will extract and configure it"
    echo ""
    echo -e "    ${YELLOW}3) Skip for now${NC}"
    echo "       Configure FireSTARR later"
    echo ""

    local choice
    read -p "Select an option [1-3] (default: 2): " choice
    choice="${choice:-2}"

    case "$choice" in
        1)
            # Use existing installation
            prompt_existing_firestarr
            ;;
        2)
            # Install from archive
            prompt_firestarr_archive
            ;;
        3)
            print_info "Skipping FireSTARR configuration - you'll need to set this up later"
            FIRESTARR_BINARY_SOURCE=""
            FIRESTARR_BINARY_PATH=""
            FIRESTARR_INSTALL_MODE="skip"
            return 1
            ;;
        *)
            print_warning "Invalid selection, skipping"
            return 1
            ;;
    esac
}

# Option 1: Use existing FireSTARR installation
prompt_existing_firestarr() {
    echo ""
    echo -e "${CYAN}Existing FireSTARR Installation${NC}"
    echo ""
    read -p "Path to FireSTARR binary: " binary_path

    # Expand ~ if present
    binary_path="${binary_path/#\~/$HOME}"

    if [ -z "$binary_path" ]; then
        print_warning "No path provided"
        return 1
    fi

    if [ ! -f "$binary_path" ]; then
        print_error "Binary not found: $binary_path"
        return 1
    fi

    if [ ! -x "$binary_path" ]; then
        print_warning "Binary exists but is not executable: $binary_path"
    fi

    # Check for existing settings.ini
    local binary_dir
    binary_dir=$(dirname "$binary_path")
    local settings_file="$binary_dir/settings.ini"

    if [ -f "$settings_file" ]; then
        print_warning "Existing settings.ini found at: $settings_file"
        echo "    Nomad will update RASTER_ROOT and FUEL_LOOKUP_TABLE to point to the Nomad dataset."
        echo ""
        read -p "Continue? [Y/n] " -n 1 -r
        echo ""
        if [[ $REPLY =~ ^[Nn]$ ]]; then
            return 1
        fi
    fi

    FIRESTARR_BINARY_PATH="$binary_path"
    FIRESTARR_INSTALL_MODE="existing"
    print_success "Will use existing FireSTARR: $binary_path"
    return 0
}

# Option 2: Install FireSTARR from archive
prompt_firestarr_archive() {
    echo ""
    echo -e "${CYAN}Install FireSTARR for Nomad${NC}"
    echo ""

    # Get platform-specific default URL
    local default_url
    default_url=$(get_default_firestarr_url)

    if [ -n "$default_url" ]; then
        echo "    A pre-built FireSTARR binary is available for your platform."
        echo "    Press Enter to download from GitHub, or provide a custom path/URL."
        echo ""
        echo "    Default: $default_url"
        echo ""
        read -p "Archive location [Enter for default]: " archive_source

        # Use default if empty
        if [ -z "$archive_source" ]; then
            archive_source="$default_url"
            print_info "Using pre-built binary from GitHub releases"
        fi
    else
        echo "    Provide a FireSTARR distribution archive (.tar.gz or .zip)"
        echo "    This can be a local file path or a URL"
        echo ""
        read -p "Archive location: " archive_source

        if [ -z "$archive_source" ]; then
            print_warning "No archive provided"
            return 1
        fi
    fi

    # Expand ~ if present
    archive_source="${archive_source/#\~/$HOME}"

    # Validate source exists (if local file)
    if [[ ! "$archive_source" =~ ^https?:// ]]; then
        if [ ! -f "$archive_source" ]; then
            print_error "Archive not found: $archive_source"
            return 1
        fi
    fi

    FIRESTARR_ARCHIVE_SOURCE="$archive_source"

    # Ask for installation directory
    echo ""
    local default_install_dir="$HOME/.local/share/nomad/firestarr"
    read -p "Installation directory [$default_install_dir]: " install_dir
    install_dir="${install_dir:-$default_install_dir}"

    # Expand ~ if present
    install_dir="${install_dir/#\~/$HOME}"

    # Convert to absolute path if relative
    if [[ ! "$install_dir" = /* ]]; then
        install_dir="$(pwd)/$install_dir"
    fi

    FIRESTARR_INSTALL_DIR="$install_dir"
    FIRESTARR_INSTALL_MODE="archive"

    print_success "Will install FireSTARR from: $archive_source"
    print_success "Installation directory: $install_dir"
    return 0
}

# Install FireSTARR from archive (.zip)
# Extracts archive and generates settings.ini
install_firestarr_from_archive() {
    local archive_source="$1"
    local install_dir="$2"
    local dataset_path="$3"

    if [ -z "$archive_source" ] || [ -z "$install_dir" ]; then
        print_error "Archive source and install directory required"
        return 1
    fi

    print_step "Installing FireSTARR from archive..."

    # Create install directory
    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would create directory: $install_dir"
    else
        mkdir -p "$install_dir"
    fi

    local archive_file="$archive_source"

    # Download if URL
    if [[ "$archive_source" =~ ^https?:// ]]; then
        print_step "Downloading archive..."
        # Preserve original extension from URL for correct extraction
        local url_ext=""
        if [[ "$archive_source" =~ \.(tar\.gz|tgz)$ ]]; then
            url_ext=".tar.gz"
        elif [[ "$archive_source" =~ \.tar$ ]]; then
            url_ext=".tar"
        elif [[ "$archive_source" =~ \.zip$ ]]; then
            url_ext=".zip"
        else
            url_ext=".zip"  # Default fallback
        fi
        archive_file="/tmp/firestarr_download_$$${url_ext}"

        if [ "$DRY_RUN" = true ]; then
            print_dry_run "Would download: $archive_source -> $archive_file"
        else
            if command -v curl &> /dev/null; then
                curl -fSL "$archive_source" -o "$archive_file"
            elif command -v wget &> /dev/null; then
                wget -q "$archive_source" -O "$archive_file"
            else
                print_error "Neither curl nor wget available for download"
                return 1
            fi

            if [ ! -f "$archive_file" ]; then
                print_error "Download failed"
                return 1
            fi
        fi
    fi

    # Extract archive
    print_step "Extracting archive..."
    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would extract: $archive_file -> $install_dir"
    else
        if [[ "$archive_file" =~ \.zip$ ]]; then
            unzip -q -o "$archive_file" -d "$install_dir"
        elif [[ "$archive_file" =~ \.(tar\.gz|tgz)$ ]]; then
            tar -xzf "$archive_file" -C "$install_dir"
        elif [[ "$archive_file" =~ \.tar$ ]]; then
            tar -xf "$archive_file" -C "$install_dir"
        else
            print_error "Unsupported archive format (use .zip, .tar.gz, or .tar)"
            return 1
        fi
    fi

    # Clean up downloaded file
    if [[ "$archive_source" =~ ^https?:// ]] && [ "$DRY_RUN" = false ]; then
        rm -f "$archive_file"
    fi

    # Find the binary (might be in a subdirectory)
    local binary_path=""
    if [ "$DRY_RUN" = true ]; then
        binary_path="$install_dir/firestarr"
        print_dry_run "Would search for firestarr binary in $install_dir"
    else
        # Look for firestarr binary (check both Unix and Windows names)
        binary_path=$(find "$install_dir" -name "firestarr" -type f 2>/dev/null | head -1)

        if [ -z "$binary_path" ]; then
            # Try Windows .exe extension
            binary_path=$(find "$install_dir" -name "firestarr.exe" -type f 2>/dev/null | head -1)
        fi

        if [ -z "$binary_path" ]; then
            # Try case-insensitive (Unix)
            binary_path=$(find "$install_dir" -iname "firestarr" -type f 2>/dev/null | head -1)
        fi

        if [ -z "$binary_path" ]; then
            # Try case-insensitive (Windows)
            binary_path=$(find "$install_dir" -iname "firestarr.exe" -type f 2>/dev/null | head -1)
        fi

        if [ -z "$binary_path" ]; then
            print_error "Could not find firestarr binary in extracted archive"
            echo "    Contents of $install_dir:"
            ls -la "$install_dir"
            return 1
        fi

        # Make executable
        chmod +x "$binary_path"
    fi

    # Configure settings.ini in the same directory as the binary
    local binary_dir
    binary_dir=$(dirname "$binary_path")
    local settings_file="$binary_dir/settings.ini"
    local raster_root="$dataset_path/generated/grid/100m"

    print_step "Configuring settings.ini..."
    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would configure $settings_file with RASTER_ROOT = $raster_root"
    else
        if [ -f "$settings_file" ]; then
            # Archive included settings.ini - update RASTER_ROOT preserving other settings
            local backup="$settings_file.backup.$(date +%Y%m%d_%H%M%S)"
            cp "$settings_file" "$backup"
            print_info "Backed up existing settings.ini to $backup"

            # Update RASTER_ROOT
            if grep -q "^RASTER_ROOT" "$settings_file"; then
                if [[ "$OSTYPE" == "darwin"* ]]; then
                    sed -i '' "s|^RASTER_ROOT.*|RASTER_ROOT = $raster_root|" "$settings_file"
                else
                    sed -i "s|^RASTER_ROOT.*|RASTER_ROOT = $raster_root|" "$settings_file"
                fi
            else
                echo "" >> "$settings_file"
                echo "# Added by Project Nomad installer - $(date)" >> "$settings_file"
                echo "RASTER_ROOT = $raster_root" >> "$settings_file"
            fi

            # Update FUEL_LOOKUP_TABLE to absolute path
            local fuel_lut_path="$dataset_path/fuel.lut"
            if grep -q "^FUEL_LOOKUP_TABLE" "$settings_file"; then
                if [[ "$OSTYPE" == "darwin"* ]]; then
                    sed -i '' "s|^FUEL_LOOKUP_TABLE.*|FUEL_LOOKUP_TABLE = $fuel_lut_path|" "$settings_file"
                else
                    sed -i "s|^FUEL_LOOKUP_TABLE.*|FUEL_LOOKUP_TABLE = $fuel_lut_path|" "$settings_file"
                fi
            else
                echo "FUEL_LOOKUP_TABLE = $fuel_lut_path" >> "$settings_file"
            fi
            print_info "Updated RASTER_ROOT and FUEL_LOOKUP_TABLE in existing settings.ini"
        else
            # No settings.ini in archive - create new one with required settings
            cat > "$settings_file" << EOF
# FireSTARR settings - generated by Project Nomad installer
# $(date)

RASTER_ROOT = $raster_root
FUEL_LOOKUP_TABLE = $dataset_path/fuel.lut
EOF
            print_info "Created new settings.ini with RASTER_ROOT and FUEL_LOOKUP_TABLE"
        fi
    fi

    # Verify
    if [ "$DRY_RUN" = false ]; then
        if [ -x "$binary_path" ]; then
            print_success "FireSTARR binary: $binary_path"
        else
            print_error "Binary not executable: $binary_path"
            return 1
        fi

        if [ -f "$settings_file" ]; then
            print_success "settings.ini: $settings_file"
        fi
    fi

    FIRESTARR_BINARY_PATH="$binary_path"
    return 0
}

# Update settings.ini for existing FireSTARR installation
update_existing_firestarr_settings() {
    local binary_path="$1"
    local dataset_path="$2"

    local binary_dir
    binary_dir=$(dirname "$binary_path")
    local settings_file="$binary_dir/settings.ini"
    local raster_root="$dataset_path/generated/grid/100m"

    print_step "Updating settings.ini for Nomad..."

    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would update $settings_file with RASTER_ROOT = $raster_root"
        return 0
    fi

    # Backup existing settings.ini if present
    if [ -f "$settings_file" ]; then
        local backup="$settings_file.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$settings_file" "$backup"
        print_info "Backed up existing settings.ini to $backup"
    fi

    # Update or create settings.ini
    local fuel_lut_path="$dataset_path/fuel.lut"

    if [ -f "$settings_file" ]; then
        # Update existing RASTER_ROOT line or append
        if grep -q "^RASTER_ROOT" "$settings_file"; then
            if [[ "$OSTYPE" == "darwin"* ]]; then
                sed -i '' "s|^RASTER_ROOT.*|RASTER_ROOT = $raster_root|" "$settings_file"
            else
                sed -i "s|^RASTER_ROOT.*|RASTER_ROOT = $raster_root|" "$settings_file"
            fi
        else
            echo "" >> "$settings_file"
            echo "# Added by Project Nomad installer - $(date)" >> "$settings_file"
            echo "RASTER_ROOT = $raster_root" >> "$settings_file"
        fi

        # Update FUEL_LOOKUP_TABLE to absolute path
        if grep -q "^FUEL_LOOKUP_TABLE" "$settings_file"; then
            if [[ "$OSTYPE" == "darwin"* ]]; then
                sed -i '' "s|^FUEL_LOOKUP_TABLE.*|FUEL_LOOKUP_TABLE = $fuel_lut_path|" "$settings_file"
            else
                sed -i "s|^FUEL_LOOKUP_TABLE.*|FUEL_LOOKUP_TABLE = $fuel_lut_path|" "$settings_file"
            fi
        else
            echo "FUEL_LOOKUP_TABLE = $fuel_lut_path" >> "$settings_file"
        fi
    else
        # Create new settings.ini with required settings
        cat > "$settings_file" << EOF
# FireSTARR settings - generated by Project Nomad installer
# $(date)

RASTER_ROOT = $raster_root
FUEL_LOOKUP_TABLE = $fuel_lut_path
EOF
    fi

    print_success "settings.ini configured with RASTER_ROOT and FUEL_LOOKUP_TABLE"
    return 0
}

# ============================================
# Git Line-Ending Check
# ============================================

check_git_autocrlf() {
    print_step "Checking git line-ending configuration..."

    if ! command -v git &> /dev/null; then
        return 0
    fi

    local autocrlf
    autocrlf=$(git config --get core.autocrlf 2>/dev/null || echo "")

    if [ "$autocrlf" = "true" ]; then
        print_warning "Git core.autocrlf is set to 'true'"
        echo ""
        echo "    This can break shell scripts with 'bad interpreter' errors."
        echo "    To fix: git rm --cached -r . && git reset --hard"
        echo ""
        read -p "Continue anyway? [y/N] " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            return 1
        fi
    else
        print_success "Git line-ending configuration OK"
    fi

    return 0
}

# ============================================
# .env Generation
# ============================================

assert_no_placeholders_in_env() {
    # Fail the install if a shipped placeholder that this install DEPENDS ON
    # survived into .env (#343).
    #
    # The original incident reported SUCCESS while pointing the dataset
    # downloader at /absolute/path/to/firestarr_data. An install that finishes
    # with a placeholder in a key it actually uses has not finished.
    #
    # But .env.example ships 14 OAuth placeholders, and OAuth is optional —
    # inert unless NOMAD_AUTH_MODE=oauth. Blocking on those would fail nearly
    # every install. Found on sulu against the real .env.example; an earlier
    # version of this check did exactly that. So placeholders are split:
    # blocking for keys in use, advisory for keys that are not.
    local blocking=()
    local advisory=()
    local line key value auth_mode

    auth_mode="$(grep -m1 -E "^NOMAD_AUTH_MODE=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"

    while IFS= read -r line; do
        case "$line" in
            \#*|"") continue ;;
        esac

        key="${line%%=*}"
        value="${line#*=}"
        [ -n "$value" ] || continue
        is_placeholder_value "$value" || continue

        case "$key" in
            NOMAD_OAUTH_*)
                # Only matters when the deployment actually authenticates this way.
                if [ "$auth_mode" = "oauth" ]; then
                    blocking+=("${key}=${value}")
                else
                    advisory+=("${key}=${value}")
                fi
                ;;
            *)
                blocking+=("${key}=${value}")
                ;;
        esac
    done < "$ENV_FILE"

    if [ "${#advisory[@]}" -gt 0 ]; then
        print_info "${#advisory[@]} optional placeholder(s) left unset (OAuth is not in use) — fine to ignore."
    fi

    if [ "${#blocking[@]}" -gt 0 ]; then
        print_error "Configuration incomplete — these hold shipped placeholders and this install uses them:"
        for line in "${blocking[@]}"; do
            print_error "    $line"
        done
        print_error "Set them in $ENV_FILE and re-run. Nothing was left half-configured silently."
        return 1
    fi

    return 0
}

is_placeholder_value() {
    # True when a value is one of OUR shipped placeholders rather than something
    # an operator chose (#343).
    #
    # .env.example ships non-empty placeholders, and the installer copies it to
    # .env before writing any key. The #292 rule below ("never overwrite an
    # existing non-empty value") could not tell the two apart, so it preserved
    # the placeholder and discarded the answer given at the prompt. 5.5 GB of
    # fuel rasters landed in a literal /absolute/path/to/firestarr_data.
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
        print_dry_run "Would set $key=$value"
        return 0
    fi

    # Preserve an existing, non-empty value — never overwrite a user's .env.
    # (#292 demo lesson: the installer clobbered a manually-set host port on
    # re-run, which broke the Cloudflare tunnel. Set-if-absent only.)
    #
    # EXCEPT a placeholder we shipped ourselves (#343): that is not an operator
    # value, and preserving it silently discards the answer they just gave.
    if grep -qE "^${key}=.+" "$ENV_FILE" 2>/dev/null; then
        existing_value="$(grep -m1 -E "^${key}=" "$ENV_FILE" | cut -d= -f2-)"

        if is_placeholder_value "$existing_value"; then
            print_warning "Replacing placeholder ${key}=${existing_value}"
        else
            print_info "Keeping existing ${key} (not overwriting)"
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

generate_env_file() {
    print_step "Generating .env configuration..."

    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would generate/update .env file"
    else
        # Backup existing .env if present
        if [ -f "$ENV_FILE" ]; then
            local backup="$ENV_FILE.backup.$(date +%Y%m%d_%H%M%S)"
            cp "$ENV_FILE" "$backup"
            print_info "Backed up existing .env to $backup"
        fi

        # Start with example as template if no .env exists
        if [ ! -f "$ENV_FILE" ] && [ -f "$ENV_EXAMPLE" ]; then
            cp "$ENV_EXAMPLE" "$ENV_FILE"
            print_info "Created .env from .env.example"
        elif [ ! -f "$ENV_FILE" ]; then
            touch "$ENV_FILE"
            print_info "Created new .env file"
        fi
    fi

    # Update values based on wizard selections
    update_env_value "NOMAD_DEPLOYMENT_MODE" "$NOMAD_DEPLOYMENT_MODE"
    update_env_value "NOMAD_HOME_TIMEZONE" "$NOMAD_HOME_TIMEZONE"
    # Usage log (#332). Both keys are REQUIRED - the backend will not start
    # without them. The path MUST be on a mounted volume: a path outside a mount
    # lives on the container overlay and is destroyed on every recreate, and the
    # writes succeed, so the loss is silent.
    if [ "$FIRESTARR_EXECUTION_MODE" = "binary" ]; then
        update_env_value "NOMAD_USAGE_LOG_PATH" "${FIRESTARR_DATASET_PATH}/usage/usage.jsonl"
    else
        update_env_value "NOMAD_USAGE_LOG_PATH" "/appl/data/usage/usage.jsonl"
    fi
    update_env_value "NOMAD_USAGE_LOG_MAX_BYTES" "52428800"
    update_env_value "FIRESTARR_DATASET_PATH" "$FIRESTARR_DATASET_PATH"
    update_env_value "FIRESTARR_EXECUTION_MODE" "$FIRESTARR_EXECUTION_MODE"

    # COMPOSE_PROJECT_NAME (#570): required in docker mode, asked for, never defaulted.
    if [ "${FIRESTARR_EXECUTION_MODE:-docker}" = "docker" ]; then
        if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
            if ! COMPOSE_PROJECT_NAME="$(prompt_compose_project_name "$env_file")"; then
                print_error "COMPOSE_PROJECT_NAME is required in docker mode and no name was given."
                print_error "The backend refuses to start without it. Re-run and supply a name, or"
                print_error "set COMPOSE_PROJECT_NAME in the environment before running this installer."
                return 1
            fi
        fi
        update_env_value "COMPOSE_PROJECT_NAME" "$COMPOSE_PROJECT_NAME"
    fi

    if [ -n "$NOMAD_DATA_PATH" ]; then
        update_env_value "NOMAD_DATA_PATH" "$NOMAD_DATA_PATH"
    fi

    if [ -n "$NOMAD_PORT" ]; then
        update_env_value "PORT" "$NOMAD_PORT"
        # Metal mode: set API URL using configured hostname and port
        if [ -z "$NOMAD_SERVER_HOSTNAME" ]; then
            print_error "NOMAD_SERVER_HOSTNAME is not set. Cannot configure API URL."
            exit 1
        fi
        update_env_value "VITE_API_PORT" "$NOMAD_PORT"
        update_env_value "VITE_API_BASE_URL" "http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_PORT}"
    fi

    if [ -n "$NOMAD_FRONTEND_HOST_PORT" ]; then
        update_env_value "NOMAD_FRONTEND_HOST_PORT" "$NOMAD_FRONTEND_HOST_PORT"
    fi

    if [ -n "$NOMAD_BACKEND_HOST_PORT" ]; then
        update_env_value "NOMAD_BACKEND_HOST_PORT" "$NOMAD_BACKEND_HOST_PORT"
    fi

    # Persist server hostname (used by OAuth to construct callback URLs)
    if [ -n "$NOMAD_SERVER_HOSTNAME" ]; then
        update_env_value "NOMAD_SERVER_HOSTNAME" "$NOMAD_SERVER_HOSTNAME"
    fi

    # Set API base URL for Docker deployments (frontend needs to know where backend is)
    # Only apply in Docker mode - metal mode already set these correctly above
    if [ "$NOMAD_INFRA" = "docker" ] && [ -n "$NOMAD_SERVER_HOSTNAME" ] && [ -n "$NOMAD_BACKEND_HOST_PORT" ]; then
        update_env_value "VITE_API_BASE_URL" "http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_BACKEND_HOST_PORT}"
        update_env_value "VITE_API_PORT" "$NOMAD_BACKEND_HOST_PORT"
    fi

    # --- Crash & error reporting consent (Sentry, #313) ---
    # OFF by default. Only on explicit opt-in do we inject CIFFC's Sentry DSNs,
    # which the frontend build bakes in (VITE_SENTRY_DSN) and the backend reads
    # at runtime (SENTRY_DSN). No DSN => the app never phones home. The frontend
    # DSN is public (ships in the browser bundle); the backend DSN is server-side.
    SENTRY_FRONTEND_DSN_CIFFC="https://1260ee8a9108d645b99331926186fe9b@o4511356192751616.ingest.us.sentry.io/4511570358894592"
    SENTRY_BACKEND_DSN_CIFFC="https://ae5f37e92bcaa761abe6f8856708684c@o4511356192751616.ingest.us.sentry.io/4511808188907520"

    SENTRY_OPT_IN="no"
    if [ -n "$NOMAD_ERROR_REPORTING" ]; then
        # Non-interactive override for headless installs: NOMAD_ERROR_REPORTING=true
        case "$(printf '%s' "$NOMAD_ERROR_REPORTING" | tr '[:upper:]' '[:lower:]')" in
            true|yes|y|1) SENTRY_OPT_IN="yes" ;;
        esac
    elif [ -t 0 ] && [ "$DRY_RUN" != true ]; then
        echo ""
        echo "  Crash & error reporting"
        echo "  Nomad can report crashes and errors to the development team to help fix"
        echo "  bugs. Reports are scrubbed of personal data before sending. This is"
        echo "  optional and can be turned off later by clearing the DSNs in .env."
        read -p "  Allow Nomad to report crashes and errors? [y/N] " -n 1 -r
        echo ""
        if [[ "$REPLY" =~ ^[Yy]$ ]]; then
            SENTRY_OPT_IN="yes"
        fi
    fi

    if [ "$SENTRY_OPT_IN" = "yes" ]; then
        update_env_value "VITE_SENTRY_DSN" "$SENTRY_FRONTEND_DSN_CIFFC"
        update_env_value "SENTRY_DSN" "$SENTRY_BACKEND_DSN_CIFFC"
        print_success "Crash & error reporting ENABLED (Sentry)"
    else
        # Honor the opt-out even on re-install: blank any existing DSNs so a prior
        # opt-in cannot keep phoning home after the user changes their mind.
        if [ "$DRY_RUN" != true ]; then
            for _k in VITE_SENTRY_DSN SENTRY_DSN; do
                if grep -qE "^${_k}=.+" "$ENV_FILE" 2>/dev/null; then
                    if [[ "$OSTYPE" == "darwin"* ]]; then
                        sed -i '' "s|^${_k}=.*|${_k}=|" "$ENV_FILE"
                    else
                        sed -i "s|^${_k}=.*|${_k}=|" "$ENV_FILE"
                    fi
                fi
            done
        fi
        print_info "Crash & error reporting disabled (no data will be sent)"
    fi

    if [ -n "$NOMAD_AGENCY_ID" ]; then
        update_env_value "NOMAD_AGENCY_ID" "$NOMAD_AGENCY_ID"
    fi

    if [ -n "$FIRESTARR_BINARY_PATH" ]; then
        update_env_value "FIRESTARR_BINARY_PATH" "$FIRESTARR_BINARY_PATH"
    fi

    if [ -n "$FIRESTARR_IMAGE" ]; then
        update_env_value "FIRESTARR_IMAGE" "$FIRESTARR_IMAGE"
    fi

    # ACN database settings
    if [ "$NOMAD_DEPLOYMENT_MODE" = "ACN" ]; then
        update_env_value "NOMAD_DB_CLIENT" "$NOMAD_DB_CLIENT"
        update_env_value "NOMAD_DB_HOST" "$NOMAD_DB_HOST"
        update_env_value "NOMAD_DB_PORT" "$NOMAD_DB_PORT"
        update_env_value "NOMAD_DB_NAME" "$NOMAD_DB_NAME"
        update_env_value "NOMAD_DB_USER" "$NOMAD_DB_USER"
        update_env_value "NOMAD_DB_PASSWORD" "$NOMAD_DB_PASSWORD"
    fi

    print_success ".env file configured"
}

# ============================================
# Installation Functions
# ============================================

install_dataset() {
    print_step "Installing FireSTARR dataset..."

    local install_script="$SCRIPT_DIR/install-firestarr-dataset.sh"

    if [ ! -f "$install_script" ]; then
        print_error "Install script not found: $install_script"
        return 1
    fi

    # Export download dir so dataset script can use it
    export FIRESTARR_DOWNLOAD_DIR
    run_cmd bash "$install_script"
}

ensure_sims_writable() {
    local sims_dir="$FIRESTARR_DATASET_PATH/sims"

    if [ "$DRY_RUN" = true ]; then
        print_dry_run "Would create and set permissions on $sims_dir"
        return 0
    fi

    if [ ! -d "$sims_dir" ]; then
        print_step "Creating sims directory..."
        mkdir -p "$sims_dir"
    fi

    print_step "Setting sims directory permissions..."
    chmod 755 "$sims_dir"
    print_success "sims directory is writable"
}

install_all_docker() {
    print_step "Installing: All Docker configuration"
    echo ""

    # 1. Generate .env
    generate_env_file

    # 2. Configure FireSTARR image
    # Always reconfigure — stale values from a previous .env must not bypass
    # the image selection prompt or override the installer's pinned tags.
    FIRESTARR_IMAGE=""
    VERSION="${VERSION:-0.9.5.4}"
    if ! configure_firestarr_image; then
        print_error "Cannot proceed - CPU does not meet FireSTARR requirements"
        exit 1
    fi
    update_env_value "FIRESTARR_IMAGE" "$FIRESTARR_IMAGE"

    # 3. Install dataset based on mode selected in wizard
    case "$DATASET_INSTALL_MODE" in
        existing)
            print_success "Using existing dataset: $FIRESTARR_DATASET_PATH"
            ;;
        download)
            echo ""
            read -p "Install FireSTARR dataset now? [Y/n] " -n 1 -r
            echo ""
            if [[ ! $REPLY =~ ^[Nn]$ ]]; then
                install_dataset
            fi
            ;;
        skip|"")
            print_warning "Dataset installation skipped"
            ;;
    esac

    # 4. Ensure sims directory
    ensure_sims_writable

    # 5. Verify disk space for Docker images (need ~10GB)
    echo ""
    print_step "Checking remaining disk space for Docker images..."
    if ! check_disk_space "$FIRESTARR_DATASET_PATH" 10 "Docker images"; then
        print_error "Insufficient disk space remaining for Docker images"
        echo "    Docker needs ~10GB to build/pull images for frontend, backend, and FireSTARR."
        echo "    Free up disk space or use a larger volume before continuing."
        exit 1
    fi

    # 6. Pull/build Docker images
    print_step "Building/pulling Docker images..."
    run_cmd docker compose -f "$PROJECT_DIR/docker-compose.yaml" build
    run_cmd docker compose -f "$PROJECT_DIR/docker-compose.yaml" pull firestarr-app

    print_success "All Docker installation complete!"
    echo ""
    echo "To start Project Nomad:"
    echo "    cd $PROJECT_DIR"
    echo "    docker compose up -d"
    echo ""
    source "$ENV_FILE"
    local access_hostname="${NOMAD_SERVER_HOSTNAME}"
    echo "Access Nomad at: http://${access_hostname}:$NOMAD_FRONTEND_HOST_PORT"
}

install_all_metal() {
    print_step "Installing: All Metal configuration"
    echo ""

    # 1. Generate .env
    generate_env_file

    # 2. Install dataset based on mode selected in wizard
    case "$DATASET_INSTALL_MODE" in
        existing)
            print_success "Using existing dataset: $FIRESTARR_DATASET_PATH"
            ;;
        download)
            echo ""
            read -p "Install FireSTARR dataset now? [Y/n] " -n 1 -r
            echo ""
            if [[ ! $REPLY =~ ^[Nn]$ ]]; then
                install_dataset
            fi
            ;;
        skip|"")
            print_warning "Dataset installation skipped"
            ;;
    esac

    # 3. Ensure sims directory
    ensure_sims_writable

    # 4. Install/configure FireSTARR binary based on selected mode
    case "$FIRESTARR_INSTALL_MODE" in
        archive)
            # Install from archive
            if install_firestarr_from_archive "$FIRESTARR_ARCHIVE_SOURCE" "$FIRESTARR_INSTALL_DIR" "$FIRESTARR_DATASET_PATH"; then
                update_env_value "FIRESTARR_BINARY_PATH" "$FIRESTARR_BINARY_PATH"
            fi
            ;;
        existing)
            # Use existing installation, update settings.ini
            update_existing_firestarr_settings "$FIRESTARR_BINARY_PATH" "$FIRESTARR_DATASET_PATH"
            update_env_value "FIRESTARR_BINARY_PATH" "$FIRESTARR_BINARY_PATH"
            ;;
        skip|"")
            print_warning "FireSTARR binary not configured"
            echo "    You'll need to set FIRESTARR_BINARY_PATH in .env"
            ;;
    esac

    # 6. Install Node.js dependencies (including devDependencies for build)
    # Explicitly include dev deps — tsc and vite are needed to compile.
    # Override NODE_ENV to prevent npm from skipping devDependencies
    # when NODE_ENV=production is set in the environment or .env.
    print_step "Installing Node.js dependencies..."
    run_cmd env NODE_ENV=development npm --prefix "$PROJECT_DIR" install --include=dev

    # 7. Rebuild native modules (handles Node.js version changes)
    # Native addons like better-sqlite3 must match the running Node ABI.
    print_step "Rebuilding native modules..."
    run_cmd npm --prefix "$PROJECT_DIR" rebuild

    # 8. Clear Vite cache to ensure fresh build with new .env values
    print_step "Clearing Vite cache..."
    rm -rf "$PROJECT_DIR/frontend/node_modules/.vite" "$PROJECT_DIR/frontend/dist" 2>/dev/null || true

    # 9. Build backend and frontend
    print_step "Building Nomad..."
    run_cmd npm --prefix "$PROJECT_DIR" run build

    print_success "All Metal installation complete!"
    echo ""
    echo "To start Project Nomad (development):"
    echo "    cd $PROJECT_DIR"
    echo "    npm run dev"
    echo ""
    echo "To start Project Nomad (production):"
    echo "    cd $PROJECT_DIR"
    echo "    npm run start"
    echo ""
    echo "Access at: http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_PORT}"
}

# ============================================
# Verification
# ============================================

verify_installation() {
    echo ""
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              Installation Verification${NC}"
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo ""

    local warnings=0
    local errors=0

    # Check .env
    if [ -f "$ENV_FILE" ] || [ "$DRY_RUN" = true ]; then
        print_success ".env file exists"
    else
        print_error ".env file not created"
        ((errors++))
    fi

    # Check dataset
    if [ -d "$FIRESTARR_DATASET_PATH/generated/grid" ]; then
        print_success "FireSTARR dataset installed"
    else
        print_warning "FireSTARR dataset not found"
        ((warnings++))
    fi

    # Infrastructure-specific checks
    if [ "$NOMAD_INFRA" = "docker" ]; then
        if [ "$DRY_RUN" = true ] || docker compose -f "$PROJECT_DIR/docker-compose.yaml" config &> /dev/null; then
            print_success "Docker Compose configuration valid"
        else
            print_error "Docker Compose configuration invalid"
            ((errors++))
        fi
    fi

    if [ "$NOMAD_INFRA" = "metal" ]; then
        if [ -d "$PROJECT_DIR/node_modules" ] || [ "$DRY_RUN" = true ]; then
            print_success "Node.js dependencies installed"
        else
            print_warning "Node.js dependencies not installed"
            ((warnings++))
        fi

        if [ -d "$PROJECT_DIR/backend/dist" ] && [ -d "$PROJECT_DIR/frontend/dist" ] || [ "$DRY_RUN" = true ]; then
            print_success "Applications built"
        else
            print_warning "Applications not built"
            ((warnings++))
        fi
    fi

    if [ "$FIRESTARR_INFRA" = "docker" ]; then
        if [ "$DRY_RUN" = true ]; then
            print_success "FireSTARR Docker image (dry run)"
        elif [ -n "$FIRESTARR_IMAGE" ] && docker image inspect "$FIRESTARR_IMAGE" &> /dev/null 2>&1; then
            print_success "FireSTARR Docker image available"
        else
            print_warning "FireSTARR Docker image not pulled"
            ((warnings++))
        fi
    fi

    if [ "$FIRESTARR_INFRA" = "metal" ]; then
        if [ -n "$FIRESTARR_BINARY_PATH" ] && [ -x "$FIRESTARR_BINARY_PATH" ]; then
            print_success "FireSTARR binary available"
        else
            print_warning "FireSTARR binary not configured"
            ((warnings++))
        fi
    fi

    echo ""
    if [ $errors -eq 0 ] && [ $warnings -eq 0 ]; then
        print_success "Verification complete - all checks passed"
    elif [ $errors -eq 0 ]; then
        print_warning "Verification complete - $warnings warning(s)"
    else
        print_error "Verification found $errors error(s) and $warnings warning(s)"
    fi

    return $errors
}

# ============================================
# Summary
# ============================================

print_summary() {
    echo ""
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              Configuration Summary${NC}"
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo "    Deployment Mode:         $NOMAD_DEPLOYMENT_MODE"
    echo "    Nomad Infrastructure:    $NOMAD_INFRA"
    echo "    FireSTARR Infrastructure: $FIRESTARR_INFRA"
    if [ -n "$NOMAD_PORT" ]; then
    echo "    Server Port:             $NOMAD_PORT"
    fi
    if [ -n "$NOMAD_SERVER_HOSTNAME" ]; then
    echo "    Server Hostname:         $NOMAD_SERVER_HOSTNAME"
    fi
    if [ -n "$NOMAD_FRONTEND_HOST_PORT" ]; then
    echo "    Frontend Port:           $NOMAD_FRONTEND_HOST_PORT"
    fi
    if [ -n "$NOMAD_BACKEND_HOST_PORT" ]; then
    echo "    Backend Port:            $NOMAD_BACKEND_HOST_PORT"
    fi
    if [ "$DATASET_INSTALL_MODE" = "existing" ]; then
    echo "    Dataset Path:            $FIRESTARR_DATASET_PATH (existing)"
    elif [ "$DATASET_INSTALL_MODE" = "download" ]; then
    echo "    Dataset Path:            $FIRESTARR_DATASET_PATH (will download)"
    else
    echo "    Dataset Path:            $FIRESTARR_DATASET_PATH (skipped)"
    fi
    echo "    Execution Mode:          $FIRESTARR_EXECUTION_MODE"
    if [ "$FIRESTARR_EXECUTION_MODE" = "docker" ] && [ -n "$FIRESTARR_IMAGE" ]; then
    echo "    FireSTARR Image:         $FIRESTARR_IMAGE"
    fi
    if [ "$FIRESTARR_EXECUTION_MODE" = "binary" ]; then
    if [ "$FIRESTARR_INSTALL_MODE" = "archive" ]; then
    echo "    FireSTARR Archive:       $FIRESTARR_ARCHIVE_SOURCE"
    echo "    FireSTARR Install Dir:   $FIRESTARR_INSTALL_DIR"
    elif [ "$FIRESTARR_INSTALL_MODE" = "existing" ]; then
    echo "    FireSTARR Binary:        $FIRESTARR_BINARY_PATH (existing)"
    elif [ -n "$FIRESTARR_BINARY_PATH" ]; then
    echo "    FireSTARR Binary:        $FIRESTARR_BINARY_PATH"
    fi
    fi
    if [ "$NOMAD_DEPLOYMENT_MODE" = "ACN" ]; then
    echo "    Agency ID:               $NOMAD_AGENCY_ID"
    echo "    Database:                $NOMAD_DB_CLIENT://$NOMAD_DB_HOST:$NOMAD_DB_PORT/$NOMAD_DB_NAME"
    fi
    echo ""
}

# ============================================
# Main Function
# ============================================

main() {
    print_header

    # Check installer's own prerequisites FIRST (git, curl, tar, unzip)
    check_installer_prerequisites

    # Change to project directory
    cd "$PROJECT_DIR"

    # Load existing .env if present
    if [ -f "$ENV_FILE" ]; then
        set -a
        source "$ENV_FILE"
        set +a
    fi

    # Run wizard
    step1_deployment_mode
    step2_infrastructure
    step3_paths

    # Show summary
    print_summary

    echo ""
    read -p "Proceed with installation? [Y/n] " -n 1 -r
    echo ""
    if [[ $REPLY =~ ^[Nn]$ ]]; then
        print_info "Installation cancelled"
        exit 0
    fi

    # Git line ending check
    if ! check_git_autocrlf; then
        exit 1
    fi

    # Validate prerequisites
    if ! validate_prerequisites; then
        if [ "$DRY_RUN" = false ]; then
            print_error "Prerequisites not met. Please install required dependencies."
            exit 1
        fi
    fi

    # Run appropriate installation
    case "$NOMAD_INFRA" in
        docker)
            install_all_docker
            ;;
        metal)
            install_all_metal
            ;;
    esac

    # Verification
    verify_installation

    # No shipped placeholder may survive into .env (#343). The original
    # incident reported success while pointing the downloader at
    # /absolute/path/to/firestarr_data, so "complete" has to mean configured.
    if [ "$DRY_RUN" != true ]; then
        if ! assert_no_placeholders_in_env; then
            echo ""
            echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
            print_error "Project Nomad setup did NOT complete"
            echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
            exit 1
        fi
    fi

    echo ""
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    if [ "$DRY_RUN" = true ]; then
        print_info "Dry run complete - no changes were made"
    else
        print_success "Project Nomad setup complete!"
    fi
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
}

# Run main function
main "$@"
