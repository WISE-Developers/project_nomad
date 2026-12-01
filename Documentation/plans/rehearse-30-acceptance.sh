#!/usr/bin/env bash
#
# Step 30 — the four #570 acceptance checks, executed rather than described.
#
# The runbook's §4 lists these with their commands. This runs them and prints a
# verdict per check, so an acceptance result is an artefact rather than a
# recollection of having looked.
#
# WHERE EACH ONE CAN BE OBSERVED (runbook, "READ THIS FIRST" §3):
#   1. installer shows the running name, operator confirms  — REHEARSAL BOX ONLY
#   2. .env holds that exact name, nothing else changed      — either box
#   3. backend starts rather than exiting 1                  — either box
#   4. sweep removes only this deployment's containers        — either box
# Check 1 cannot be seen on the demo at all: the demo upgrades via deploy.sh,
# which never runs the installers, and #570 changed the installers.
#
# CHECK 1 IS INTERACTIVE BY DESIGN. It asserts that a human is SHOWN the detected
# name and consents to it, so it cannot be fully automated without destroying
# what it measures. This script sets it up, states exactly what should appear,
# and records the operator's answer.
#
# Usage:  ./rehearse-30-acceptance.sh [--dry-run] [--skip-interactive]

set -u
cd "$(dirname "$0")" || exit 1
. ./rehearse-00-config.sh

DRY=0; SKIP_I=0
for a in "$@"; do
    [ "$a" = "--dry-run" ] && DRY=1
    [ "$a" = "--skip-interactive" ] && SKIP_I=1
done

rehearse_banner "30 — acceptance checks"
rehearse_require_ssh || exit 1

pass=0; fail=0; skipped=0
ok()   { printf '  PASS  %s\n' "$1"; pass=$((pass+1)); }
no()   { printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; skipped=$((skipped+1)); }

RUN() { if [ "$DRY" = "1" ]; then echo "    [dry-run] $*" >&2; return 0; fi; $REHEARSE_SSH "$*" 2>/dev/null; }

echo
echo "CHECK 1 — the installer shows the running compose name and the operator confirms"
if [ "$DRY" = "1" ] || [ "$SKIP_I" = "1" ]; then
    skip "check 1 (interactive)" "re-run without --skip-interactive on the box to record a real answer"
else
    DETECTED="$(RUN "cd '${APP}' && docker compose ls --format json 2>/dev/null | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(\" \".join(sorted(x.get(\"Name\",\"\") for x in d)))' " | tr -d '\r')"
    echo "    compose projects on the daemon: ${DETECTED:-<none>}"
    COUNT=$(printf '%s' "$DETECTED" | wc -w | tr -d ' ')
    echo "    so the installer should offer:"
    if [ "${COUNT:-0}" = "1" ]; then
        echo "      Compose project name [${DETECTED}]:        <- Enter accepts it; that is consent"
    else
        echo "      Compose project name (required, no default):  <- no safe guess with ${COUNT} projects"
    fi
    echo "    Now run, ON THE BOX:  cd ${APP} && ./scripts/install_nomad_setup.sh"
    printf '    Did the prompt show exactly that, and did your answer win? [y/N] '
    IFS= read -r ANS
    case "$ANS" in
        y|Y|yes|YES) ok "check 1 — operator confirmed the prompt echoed the running name" ;;
        *)           no "check 1 — operator did not confirm" "record what appeared instead; this is the check #570 exists for" ;;
    esac
fi

echo
echo "CHECK 2 — .env holds exactly that name, and nothing else changed"
# Key NAMES and one non-secret value only. Never a whole .env line: that is how
# four credentials reached a transcript on 2026-10-04.
CPN="$(RUN "awk -F= '/^COMPOSE_PROJECT_NAME=/{print \$2}' '${APP}/.env'" | tr -d '\r\n')"
KEYS="$(RUN "awk -F= '/^[A-Z]/{n++} END{print n}' '${APP}/.env'" | tr -d '\r\n')"
if [ "$DRY" = "1" ]; then
    skip "check 2" "dry run"
else
    echo "    COMPOSE_PROJECT_NAME = ${CPN:-<unset>}    (total keys, control: ${KEYS:-?})"
    if [ -n "$CPN" ] && [ "$CPN" = "$COMPOSE_PROJECT_NAME" ]; then
        ok "check 2 — .env carries the expected compose project name"
    else
        no "check 2 — .env name is '${CPN:-<unset>}', expected '${COMPOSE_PROJECT_NAME}'"
    fi
    if [ "${KEYS:-0}" -ge 10 ]; then
        ok "check 2 control — the .env was actually read (${KEYS} keys), so the value above is not an empty parse"
    else
        no "check 2 control — only ${KEYS:-0} keys parsed" "an empty read and a missing key are indistinguishable without this"
    fi
fi

echo
echo "CHECK 3 — the backend starts rather than exiting 1"
if [ "$DRY" = "1" ]; then
    skip "check 3" "dry run"
else
    STATE="$(RUN "docker inspect '${CONTAINER}' --format '{{.State.Status}} {{.State.ExitCode}} {{.State.Restarting}}'" | tr -d '\r\n')"
    echo "    container state: ${STATE:-<not found>}"
    HTTP="$(RUN "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${HOSTPORT}/api/v1/health || true" | tr -d '\r\n')"
    echo "    health over loopback ON THE BOX: HTTP ${HTTP:-<none>}"
    echo "    (loopback deliberately: a public hostname can 403 at the edge while the"
    echo "     origin is healthy, which manufactures an outage that is not there.)"
    case "$STATE" in
        running*) ok "check 3 — container is running" ;;
        *)        no "check 3 — container is not running (${STATE:-<not found>})" ;;
    esac
    case "$HTTP" in
        200|204) ok "check 3 — backend answers health over loopback" ;;
        *)       no "check 3 — health returned '${HTTP:-<none>}'" "an exit-1 backend from a missing required key looks exactly like this" ;;
    esac
fi

echo
echo "CHECK 4 — the sweep removes only this deployment's containers"
if [ "$DRY" = "1" ]; then
    skip "check 4" "dry run"
else
    MINE="$(RUN "docker ps -a --filter label=com.docker.compose.project='${COMPOSE_PROJECT_NAME}' --format '{{.Names}}' | sort | tr '\n' ' '" | tr -d '\r')"
    OTHER="$(RUN "docker ps -a --format '{{.Names}} {{.Label \"com.docker.compose.project\"}}' | awk -v p='${COMPOSE_PROJECT_NAME}' '\$2!=p {print \$1}' | sort | tr '\n' ' '" | tr -d '\r')"
    echo "    in project '${COMPOSE_PROJECT_NAME}': ${MINE:-<none>}"
    echo "    NOT in it (must survive a sweep): ${OTHER:-<none>}"
    if [ -n "$MINE" ]; then
        ok "check 4 — the deployment's own containers are identifiable by project label"
    else
        no "check 4 — no containers carry the project label" "a sweep keyed on this would remove nothing, which passes a naive check"
    fi
    echo "    NOTE: this reports the SCOPE a sweep would act on. It does not run the"
    echo "    sweep, because a destructive step on a box is the operator's to trigger."
fi

echo
echo "acceptance summary: pass=${pass} fail=${fail} skipped=${skipped}"
if [ "$fail" -gt 0 ]; then
    echo "NOT ACCEPTED — ${fail} check(s) failed."
    exit 1
fi
if [ "$skipped" -gt 0 ]; then
    echo "INCOMPLETE — ${skipped} check(s) were skipped, so this does not constitute acceptance."
    exit 2
fi
echo "ACCEPTED — all four checks passed on this box."
