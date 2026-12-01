#!/usr/bin/env bash
#
# The shipped tree must not carry a dependency version that a known advisory
# names, where a pin can reach it (#619).
#
# THE CASE THIS WAS WRITTEN FOR. GHSA-ghv9-86vm-4v8m, critical, is
# `cross-spawn >=7.0.0 <7.1.0` — command injection on Windows when spawning
# batch files. The shipped tree carried `7.0.6` through two transitive paths,
# neither of them a direct dependency:
#
#   @modelcontextprotocol/sdk -> cross-spawn
#   swagger-jsdoc -> glob -> foreground-child -> cross-spawn
#
# So the fix is an `overrides` entry in the ROOT package.json, which is the only
# place npm honours one for a workspace install, and NOT a direct dependency the
# backend does not use.
#
# WHY IT ASSERTS THE LOCKFILE RATHER THAN package.json. An `overrides` entry is
# a declared intention; `package-lock.json` is what `npm ci` installs, and CI
# installs from the lockfile. #580 was prolonged by exactly that distinction —
# a test that read the config and never looked at the artefact. A declared
# value is not a running value.
#
# WHY IT DOES NOT CALL `npm audit`. That would re-measure the advisory database
# rather than this repository, so it would start failing the day an unrelated
# advisory lands and pass the day one is withdrawn. The advisory gate
# (scripts/audit-shipped-tree.mjs) is the right place for that. This asserts the
# PIN HELD.
#
# Deps: bash 3.x (macOS default), node. Exit 0 = pass, 1 = fail.

set -u
cd "$(dirname "$0")/../.." || exit 1

fails=0
good() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; fails=$((fails+1)); }

[ -f package-lock.json ] || { echo "missing package-lock.json"; exit 1; }

# Every resolved cross-spawn in the lockfile, one version per line. Dev-only
# entries are excluded the way the shipped-tree audit excludes them.
read_versions() {
  node -e '
    const fs = require("fs");
    const lock = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    const out = [];
    for (const [path, meta] of Object.entries(lock.packages || {})) {
      if (!/(^|\/)node_modules\/cross-spawn$/.test(path)) continue;
      if (meta.dev || meta.peer || meta.optional) continue;
      if (meta.version) out.push(meta.version);
    }
    console.log(out.join("\n"));
  ' "$1"
}

versions="$(read_versions package-lock.json)"
count="$(printf '%s' "$versions" | grep -c . || true)"

# ---------------------------------------------------------------------------
# 1. THE PRESENCE ASSERTION, FIRST. Without it everything below passes
#    vacuously the day the dependency is renamed, removed, or the lockfile
#    format changes — an absence assertion with no presence assertion beside it
#    cannot tell "clean" from "looked in the wrong place".
# ---------------------------------------------------------------------------
if [ "${count:-0}" -ge 1 ]; then
  good "the lockfile parser found cross-spawn in the shipped tree ($count entr$([ "$count" = 1 ] && echo y || echo ies))"
else
  bad "the lockfile parser found cross-spawn in the shipped tree" \
      "found none — either it is genuinely gone (then delete this suite) or the parser is looking in the wrong place, and those read identically"
fi

# ---------------------------------------------------------------------------
# 2. THE DEFECT. No resolved version may fall in the advisory's range.
# ---------------------------------------------------------------------------
bad_versions="$(node -e '
  const vs = process.argv.slice(1).filter(Boolean);
  const lt = (v) => {
    const [a,b,c] = v.split("-")[0].split(".").map(Number);
    return (a < 7) || (a === 7 && b < 1);
  };
  console.log(vs.filter(lt).join(" "));
' $versions)"

if [ -z "$bad_versions" ] && [ "${count:-0}" -ge 1 ]; then
  good "every shipped cross-spawn is >= 7.1.0, so GHSA-ghv9-86vm-4v8m cannot reach the image"
else
  bad "every shipped cross-spawn is >= 7.1.0, so GHSA-ghv9-86vm-4v8m cannot reach the image" \
      "vulnerable resolved version(s): ${bad_versions:-<none found, but the parser found no entries at all>}"
fi

# ---------------------------------------------------------------------------
# 3. THE PIN IS DECLARED WHERE npm ACTUALLY HONOURS IT. Only the root project's
#    `overrides` is read for a workspace install; one placed in backend/ or
#    frontend/ is silently ignored, which would leave the lockfile correct today
#    and unprotected after the next resolution.
# ---------------------------------------------------------------------------
root_override="$(node -e '
  const p = require("./package.json");
  const o = (p.overrides || {})["cross-spawn"];
  console.log(o || "");
')"
if [ -n "$root_override" ]; then
  good "the root package.json declares the cross-spawn override ($root_override)"
else
  bad "the root package.json declares the cross-spawn override" \
      "no overrides['cross-spawn'] in the ROOT package.json — a pin in a workspace package is ignored by npm"
fi

printf '\n'
if [ "$fails" -eq 0 ]; then printf 'all cases passed\n'; exit 0; fi
printf '%d case(s) failed\n' "$fails"; exit 1
