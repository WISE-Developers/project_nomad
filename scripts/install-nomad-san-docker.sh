#!/bin/bash
#
# Project Nomad - SAN + Docker Headless Installer
# Quick install for SAN mode with Docker infrastructure
#
# Usage:
#   curl -fsSL https://.../install-nomad-san-docker.sh | bash
#
# Environment Variables (optional, defaults shown):
#   INSTALL_DIR=./project_nomad       Where to extract Nomad
#   FIRESTARR_DATASET_PATH=~/firestarr_data   Dataset location
#   NOMAD_PORT=4901                   Backend/server port
#
# Example with custom settings:
#   curl -fsSL ... | INSTALL_DIR=./my_nomad bash
#

set -e

# Script version
INSTALLER_VERSION="1.0.0"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

print_header() {
    echo -e "${BLUE}"
    echo "╔════════════════════════════════════════════════════════════╗"
    echo "║   Project Nomad - SAN + Docker Installer v${INSTALLER_VERSION}       ║"
    echo "║              Headless / Non-Interactive Mode             ║"
    echo "╚════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
}

print_step() { echo -e "${GREEN}▶${NC} $1"; }
print_warning() { echo -e "${YELLOW}⚠${NC} $1"; }
print_error() { echo -e "${RED}✖${NC} $1"; }
print_success() { echo -e "${GREEN}✔${NC} $1"; }
print_info() { echo -e "${CYAN}ℹ${NC} $1"; }

# ============================================
# Configuration
# ============================================

# Set defaults
INSTALL_DIR="${INSTALL_DIR:-./project_nomad}"
FIRESTARR_DATASET_PATH="${FIRESTARR_DATASET_PATH:-$HOME/firestarr_data}"
FIRESTARR_DATASET_INDEX="${FIRESTARR_DATASET_INDEX:-https://fgmfiles.spyd.com/datasets/nomad/index.json}"
NOMAD_PORT="${NOMAD_PORT:-4901}"
NOMAD_FRONTEND_HOST_PORT="${NOMAD_FRONTEND_HOST_PORT:-3901}"
NOMAD_BACKEND_HOST_PORT="${NOMAD_BACKEND_HOST_PORT:-4901}"
NOMAD_SERVER_HOSTNAME="${NOMAD_SERVER_HOSTNAME:-localhost}"
# IANA zone used to stamp local timestamps in the usage log. REQUIRED by the
# backend - it will not start without it. This installer is non-interactive, so
# the value comes from the environment or falls back to Mountain time.
NOMAD_HOME_TIMEZONE="${NOMAD_HOME_TIMEZONE:-America/Edmonton}"

# FireSTARR image configuration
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
# PINNED LITERALS, AND DELIBERATELY NOT READ FROM scripts/firestarr-image.pin.
#
# This installer is documented as `curl -fsSL ... | bash` in
# Documentation/Nomad/deterministic-installers.md, so there is no sibling file to
# read: the script arrives alone, on stdin. Fetching the pin over the network
# instead was rejected -- it adds a second remote dependency at the worst possible
# moment, and a 404 on that fetch reads exactly like an empty value, which is the
# failure shape the pin exists to remove.
#
# So the values are written in, and scripts/__tests__/firestarr_image_single_source.test.sh
# asserts they EQUAL the pin. Bumping the pin without bumping these turns that
# suite red; its failure list is the checklist.
#
# NO `${VAR:-default}` HERE, which is the change. These four used to default, and
# the tag defaulted to `main-latest` -- a tag that follows the tip of CWFMF's
# `main`, so two installs on different days got different engine builds with
# nothing recording which. A silent default is a lie: the install looks fine while
# running on an assumption nobody chose. One multi-arch tag serves x86_64 and
# ARM64; Docker selects the matching architecture from the manifest list.
FIRESTARR_REGISTRY="ghcr.io/cwfmf/firestarr"
FIRESTARR_IMAGE_NAME="firestarr"
FIRESTARR_IMAGE_TAG="0.9.29"
FIRESTARR_IMAGE_TAG_ARM64="0.9.29"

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

# Derived paths
NOMAD_DATA_PATH="${NOMAD_DATA_PATH:-$FIRESTARR_DATASET_PATH}"
SIMS_OUTPUT_PATH="${SIMS_OUTPUT_PATH:-$FIRESTARR_DATASET_PATH/sims}"

# GitHub release info
REPO_OWNER="WISE-Developers"
REPO_NAME="project_nomad"
VERSION="${VERSION:-latest}"

# ============================================
# Utility Functions
# ============================================

detect_architecture() {
    local arch
    arch=$(uname -m)

    case "$arch" in
        arm64|aarch64)
            FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG_ARM64")"
            ;;
        x86_64)
            FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")"
            ;;
        *)
            FIRESTARR_IMAGE="$(firestarr_image_ref "$FIRESTARR_IMAGE_TAG")"
            ;;
    esac
}

get_latest_version() {
    local api_url="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases/latest"
    local response

    response=$(curl -fsSL "$api_url" 2>/dev/null || echo "")

    if [ -z "$response" ]; then
        print_error "Failed to fetch latest version from GitHub API"
        echo ""
        echo "This could be due to:"
        echo "  - Network connectivity issues"
        echo "  - GitHub API rate limiting"
        echo ""
        echo "To retry with explicit version:"
        echo "  curl ... | VERSION=v0.4.2 bash"
        exit 1
    fi

    VERSION=$(echo "$response" | grep -o '"tag_name": "[^"]*"' | head -1 | sed 's/.*: "\(.*\)".*/\1/')

    if [ -z "$VERSION" ]; then
        print_error "Could not parse version from GitHub API response"
        exit 1
    fi
}

# ============================================
# Prerequisites
# ============================================

check_prerequisites() {
    print_step "Checking prerequisites..."

    # Check Docker
    if ! command -v docker &> /dev/null; then
        print_error "Docker is required but not installed"
        echo ""
        echo "    Install Docker Engine and re-run this installer:"
        echo ""
        echo "      curl -fsSL https://get.docker.com | sh"
        echo ""
        exit 1
    fi

    if ! docker compose version &> /dev/null; then
        print_error "Docker Compose v2 is required"
        echo ""
        echo "    Docker Compose v2 is included with Docker Engine."
        echo "    Re-install Docker:"
        echo ""
        echo "      curl -fsSL https://get.docker.com | sh"
        echo ""
        exit 1
    fi

    print_success "Docker available"

    # Check curl
    if ! command -v curl &> /dev/null; then
        print_error "curl is required"
        exit 1
    fi

    print_success "Prerequisites satisfied"
}

# ============================================
# Download Nomad
# ============================================

download_nomad() {
    if [ "$VERSION" = "latest" ]; then
        print_step "Detecting latest version..." >&2
        get_latest_version
    fi

    print_step "Downloading Nomad ${VERSION}..." >&2

    local tarball_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/archive/refs/tags/${VERSION}.tar.gz"
    local temp_file
    temp_file=$(mktemp)

    if ! curl -fsSL "$tarball_url" -o "$temp_file"; then
        print_error "Failed to download Nomad ${VERSION}" >&2
        rm -f "$temp_file"
        exit 1
    fi

    print_success "Downloaded Nomad ${VERSION}" >&2
    echo "$temp_file"
}

extract_nomad() {
    local tarball="$1"

    print_step "Extracting to ${INSTALL_DIR}..."

    # Create install directory
    if [ -d "$INSTALL_DIR" ]; then
        print_warning "Directory exists: ${INSTALL_DIR}"
        rm -rf "${INSTALL_DIR}.backup"
        mv "$INSTALL_DIR" "${INSTALL_DIR}.backup"
        print_info "Backed up to ${INSTALL_DIR}.backup"
    fi

    mkdir -p "$INSTALL_DIR"

    # Extract
    local temp_extract
    temp_extract=$(mktemp -d)
    tar -xzf "$tarball" -C "$temp_extract"

    # Move contents up (GitHub tarballs have nested folder)
    local extracted_dir
    extracted_dir=$(find "$temp_extract" -mindepth 1 -maxdepth 1 -type d | head -1)
    mv "${extracted_dir}"/* "$INSTALL_DIR/"
    rm -rf "$temp_extract"

    print_success "Extracted to ${INSTALL_DIR}"
}

# ============================================
# Generate .env Configuration
# ============================================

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

generate_env() {
    print_step "Generating configuration..."

    local env_file="${INSTALL_DIR}/.env"

    # Create .env from example if exists
    if [ -f "${INSTALL_DIR}/.env.example" ]; then
        cp "${INSTALL_DIR}/.env.example" "$env_file"
    else
        touch "$env_file"
    fi

    # Helper function to update env values (cross-platform sed)
    update_env() {
        local key="$1"
        local value="$2"

        if grep -q "^${key}=" "$env_file" 2>/dev/null; then
            if [[ "$OSTYPE" == "darwin"* ]]; then
                sed -i '' "s|^${key}=.*|${key}=${value}|" "$env_file"
            else
                sed -i "s|^${key}=.*|${key}=${value}|" "$env_file"
            fi
        elif grep -q "^#.*${key}=" "$env_file" 2>/dev/null; then
            if [[ "$OSTYPE" == "darwin"* ]]; then
                sed -i '' "s|^#.*${key}=.*|${key}=${value}|" "$env_file"
            else
                sed -i "s|^#.*${key}=.*|${key}=${value}|" "$env_file"
            fi
        else
            echo "${key}=${value}" >> "$env_file"
        fi
    }

    # Core settings
    update_env "NOMAD_DEPLOYMENT_MODE" "SAN"
    update_env "FIRESTARR_DATASET_PATH" "$FIRESTARR_DATASET_PATH"
    # Dataset source. .env here is BUILT key-by-key, not copied from
    # .env.example, so the example's default never reaches it. Without this
    # the dataset installer refuses to run on a freshly installed system.
    update_env "FIRESTARR_DATASET_INDEX" "$FIRESTARR_DATASET_INDEX"
    update_env "FIRESTARR_EXECUTION_MODE" "docker"

    # COMPOSE_PROJECT_NAME (#570): required in docker mode, asked for, never defaulted.
    if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
        if ! COMPOSE_PROJECT_NAME="$(prompt_compose_project_name "$env_file")"; then
            print_error "COMPOSE_PROJECT_NAME is required in docker mode and no name was given."
            print_error "The backend refuses to start without it."
            return 1
        fi
    fi
    update_env "COMPOSE_PROJECT_NAME" "$COMPOSE_PROJECT_NAME"
    update_env "NOMAD_DATA_PATH" "$NOMAD_DATA_PATH"

    # Port configuration
    update_env "PORT" "$NOMAD_PORT"
    update_env "NOMAD_FRONTEND_HOST_PORT" "$NOMAD_FRONTEND_HOST_PORT"
    update_env "NOMAD_BACKEND_HOST_PORT" "$NOMAD_BACKEND_HOST_PORT"
    update_env "VITE_API_PORT" "$NOMAD_BACKEND_HOST_PORT"
    update_env "VITE_API_BASE_URL" "http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_BACKEND_HOST_PORT}"
    update_env "NOMAD_SERVER_HOSTNAME" "$NOMAD_SERVER_HOSTNAME"
    update_env "NOMAD_HOME_TIMEZONE" "$NOMAD_HOME_TIMEZONE"
    update_env "NOMAD_USAGE_LOG_PATH" "/appl/data/usage/usage.jsonl"
    update_env "NOMAD_USAGE_LOG_MAX_BYTES" "52428800"

    # FireSTARR image
    detect_architecture
    update_env "FIRESTARR_IMAGE" "$FIRESTARR_IMAGE"

    # Auth mode (SAN default)
    update_env "NOMAD_AUTH_MODE" "simple"
    update_env "VITE_AUTH_MODE" "simple"

    print_success "Configuration saved to ${env_file}"
}

# ============================================
# FireSTARR Dataset
# ============================================

check_dataset() {
    print_step "Checking FireSTARR dataset..."

    if [ -d "$FIRESTARR_DATASET_PATH/generated/grid" ]; then
        print_success "Existing dataset found at ${FIRESTARR_DATASET_PATH}"
        return 0
    fi

    print_warning "Dataset not found at ${FIRESTARR_DATASET_PATH}"
    echo ""
    echo "The FireSTARR dataset (about 3 GB per fuel year) is required for fire modeling."
    echo ""

    if [ -z "$AUTO_INSTALL_DATASET" ]; then
        echo "To auto-download, run with AUTO_INSTALL_DATASET=1:"
        echo "  curl ... | AUTO_INSTALL_DATASET=1 bash"
        echo ""
        echo "Or download manually later:"
        echo "  cd ${INSTALL_DIR}"
        echo "  ./scripts/install-firestarr-dataset.sh"
        return 0
    fi

    print_step "Auto-downloading dataset..."
    cd "$INSTALL_DIR"
    bash scripts/install-firestarr-dataset.sh
}

# ============================================
# Docker Setup
# ============================================

setup_docker() {
    print_step "Setting up Docker environment..."

    cd "$INSTALL_DIR"

    # Create sims directory
    mkdir -p "$SIMS_OUTPUT_PATH"
    chmod 755 "$SIMS_OUTPUT_PATH"

    # Pull FireSTARR image
    print_step "Pulling FireSTARR image..."
    docker compose pull firestarr-app || print_warning "FireSTARR image pull may have issues"

    # Build Nomad
    print_step "Building Nomad containers..."
    docker compose build

    print_success "Docker setup complete"
}

# ============================================
# Summary & Start
# ============================================

print_summary() {
    echo ""
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}              Installation Summary${NC}"
    echo -e "${BLUE}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo "  Deployment Mode:     SAN (Stand Alone Nomad)"
    echo "  Infrastructure:    Docker"
    echo "  Install Directory: ${INSTALL_DIR}"
    echo "  Dataset Path:      ${FIRESTARR_DATASET_PATH}"
    echo "  Access URL:        http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_FRONTEND_HOST_PORT}"
    echo ""
}

start_nomad() {
    print_step "Starting Project Nomad..."

    cd "$INSTALL_DIR"
    docker compose up -d

    print_success "Project Nomad is starting!"
    echo ""
    echo "Access Nomad at: http://${NOMAD_SERVER_HOSTNAME}:${NOMAD_FRONTEND_HOST_PORT}"
    echo ""
    echo "View logs: docker compose logs -f"
    echo "Stop:      docker compose down"
}

# ============================================
# Main
# ============================================

main() {
    # Resolve to absolute path so repeated cd $INSTALL_DIR works
    case "$INSTALL_DIR" in
        /*) ;; # already absolute
        *)  INSTALL_DIR="$(pwd)/${INSTALL_DIR#./}" ;;
    esac

    print_header

    check_prerequisites

    local tarball
    tarball=$(download_nomad)
    extract_nomad "$tarball"
    rm -f "$tarball"

    generate_env

    check_dataset

    setup_docker

    print_summary

    if [ -z "$SKIP_START" ]; then
        start_nomad
    else
        print_info "Skip start requested. To start manually:"
        echo "  cd ${INSTALL_DIR}"
        echo "  docker compose up -d"
    fi
}

main "$@"
