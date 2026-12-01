#!/usr/bin/env bash
#
# Step 40 — OAuth credentials, ONLY if the rehearsal runs in oauth mode.
#
# NOT NEEDED BY DEFAULT. rehearse-00-config.sh defaults NOMAD_AUTH_MODE=simple,
# because none of #570's four acceptance checks touches OAuth and live provider
# credentials on a short-lived box buy nothing. Run this only if someone has
# deliberately set NOMAD_AUTH_MODE=oauth.
#
# NO SECRET IS EVER WRITTEN INTO THIS FILE, A COMMAND LINE, OR THE TRANSCRIPT.
# Both values are read with `read -s`, written via python with no shell
# interpolation and no heredoc carrying the value, and reported only as a
# sha256 fingerprint. This mirrors set-github-oauth.sh, which was audited and
# found to contain no credential — only key NAMES.
#
# A NEW APP IS REQUIRED. The throwaway app for the old box was deleted
# 2026-11-30 on Franco's instruction, and its callback named no host
# (http://localhost:53000/...), which is what made identifying it hard. If a new
# one is created, record its client id somewhere durable AT CREATION TIME, not
# at teardown — the old one could only be identified afterwards because a
# fingerprint had been taken off the live box before it died.

set -u
cd "$(dirname "$0")" || exit 1
. ./rehearse-00-config.sh

rehearse_banner "40 — oauth credentials"

# The mode check comes BEFORE the box check on purpose: when the rehearsal is in
# simple mode there is nothing to do whether or not a box exists, and demanding
# one would make a no-op look like a blocked step.
if [ "${NOMAD_AUTH_MODE}" != "oauth" ]; then
    echo "NOTHING TO DO: NOMAD_AUTH_MODE is '${NOMAD_AUTH_MODE}', not 'oauth'."
    echo "  This step is skipped by design. Set NOMAD_AUTH_MODE=oauth only if the"
    echo "  rehearsal genuinely needs a provider login."
    exit 0
fi

rehearse_require_ssh || exit 1

printf 'GitHub OAuth CLIENT_ID (input hidden): '
IFS= read -rs CID; echo
printf 'GitHub OAuth CLIENT_SECRET (input hidden): '
IFS= read -rs CSEC; echo

if [ -z "$CID" ] || [ -z "$CSEC" ]; then
    echo "REFUSED: one of the two values was empty. Nothing written." >&2
    exit 1
fi

# The values travel in the environment of the remote python, never in argv and
# never in a heredoc body — credentials through a heredoc collide and write
# garbage, which has already happened once to a remote host.
CID="$CID" CSEC="$CSEC" $REHEARSE_SSH "ENVF='${APP}/.env' CID=\"\$CID\" CSEC=\"\$CSEC\" python3 - " <<'PY'
import os, pathlib, hashlib
p = pathlib.Path(os.environ["ENVF"])
want = {
    "NOMAD_OAUTH_GITHUB_CLIENT_ID": os.environ["CID"],
    "NOMAD_OAUTH_GITHUB_CLIENT_SECRET": os.environ["CSEC"],
}
lines = p.read_text().splitlines() if p.exists() else []
out, seen = [], set()
for ln in lines:
    k = ln.split("=", 1)[0].strip() if "=" in ln else None
    if k in want:
        out.append(f"{k}={want[k]}"); seen.add(k)
    else:
        out.append(ln)
for k, v in want.items():
    if k not in seen:
        out.append(f"{k}={v}")
p.write_text("\n".join(out) + "\n")
for k, v in want.items():
    fp = hashlib.sha256(v.encode()).hexdigest()[:12]
    print(f"  {k} set, sha256[:12]={fp}")
print("  values were never printed; keep the CLIENT_ID fingerprint for identifying the app later")
PY

echo "Restarting the stack so the new credentials are read..."
$REHEARSE_SSH "cd '${APP}' && docker compose up -d" >/dev/null 2>&1 || {
    echo "The restart did not report success. Check the stack by hand." >&2; exit 1; }
echo "Done. No credential appears in this output."
