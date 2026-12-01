# Rehearsal scripts — everything a rehearsal box needs, committed

**The rule (Franco, 2026-12-01).** Everything is scripted and committed:
provisioning, bringing the box to the starting version, installing the FireSTARR
image and dataset, any GDAL setup, and running the acceptance checks. **No
manual, untracked changes on a test box.** If a step has to be done by hand once
to work out what it is, it becomes a script before the rehearsal counts.

**Why.** `nomad-rehearse` was killed 2026-12-01 and the stack on it was recorded
nowhere. The FireSTARR image tag, the dataset, and the GDAL question all had to
be re-derived from the running demo afterwards. Three of the four things that
"died" turned out to be reproducible; one was never special in the first place.

## Order

| | script | what it does | needs a box? |
|---|---|---|---|
| — | *provisioning* | **Circuit's, in her workspace.** Creates the box, carrying its purpose and death date. Nothing here creates a box. | creates it |
| 00 | `rehearse-00-config.sh` | the single source of configuration; sourced, not run | no |
| 10 | `rehearse-10-starting-version.sh` | installs the demo's **current** version on a bare box | yes |
| 20 | `rehearse-20-firestarr-dataset.sh` | pins the FireSTARR image by digest, installs the dataset, asserts GDAL | yes |
| 40 | `rehearse-40-oauth-credentials.sh` | **only if** `NOMAD_AUTH_MODE=oauth`; prompts, never stores a secret in a file | yes |
| 30 | `rehearse-30-acceptance.sh` | runs the four #570 acceptance checks and prints a verdict | yes |

Every step takes `--dry-run`. `30` also takes `--skip-interactive`, which makes
it exit **2 (INCOMPLETE)** rather than claiming acceptance — a skipped check is
not a passed one.

## What was re-derived, and from where

All measured on the running demo on **2026-12-01**, not recalled:

- **FireSTARR image** — `ghcr.io/cwfmf/firestarr-cpp/firestarr:main-latest`,
  which resolved to `sha256:b4f8ca8b2ced…`. `main-latest` **floats**, so step 20
  pins by digest and reports drift against that value instead of hiding it.
- **Dataset** — installed by the repo's own `scripts/install-firestarr-dataset.sh`
  from `FIRESTARR_DATASET_INDEX=https://fgmfiles.spyd.com/datasets/nomad/index.json`
  into `generated/grid/100m/{year}/`. Years on the demo: 2023–2026; each year
  directory holds 64 files including `checksums.txt` and `dataset.json`.
- **"The four tiles"** — `fuel_11_0/5` and `dem_11_0/5` for model year 2026 are
  the **UTM-zone-11 subset of one year directory**, not a bespoke artefact. They
  were always reproducible from the index, so nothing needed recovering from the
  dead box.
- **GDAL** — nothing to set up. `backend/Dockerfile` installs `gdal-bin` and
  `libgdal-dev`, and the demo's container has `/usr/bin/gdalwarp`, GDAL 3.6.2.
  Step 20 **asserts** it rather than installing it.

## Two corrections this work produced

- **`.env.example:24` is stale.** It suggests
  `ghcr.io/cwfmf/firestarr/firestarr:0.9.20` — a different registry path *and* a
  different tag from what the demo actually runs. Not edited here; flagged.
- **The runbook's `#10` reference does not resolve.** It cites #10 as the
  prerequisite for bringing the box to the demo's version; `#10` in this repo is
  a closed, unrelated issue. Either it belongs to another repo or it is stale.
  Flagged rather than guessed.

## Secrets

None in any of these files. `rehearse-40` prompts with `read -s`, writes through
python with the value passed in the environment — never in `argv`, never in a
heredoc body, because credentials through a heredoc collide and write garbage —
and reports a `sha256[:12]` fingerprint, never a value.

**Record a new OAuth app's client id at creation time, not at teardown.** The old
throwaway app's callback named no host, so it could only be identified afterwards
because a fingerprint had been taken off the live box before it died.

## What this set deliberately does not do

- **It does not create a box.** That is Circuit's committed script.
- **It does not run the upgrade.** The upgrade under test is the runbook's §3,
  run after step 30 has established a baseline.
- **It does not run the container sweep.** Check 4 reports the scope a sweep
  would act on; triggering a destructive step on a box is the operator's call.
- **It does not waive anything.** Waiving the rehearsal remains Franco's
  decision, as on 2026-11-17, and stays a decision rather than an omission.

## The window is narrower than it looks

The gate is this runbook against **the exact head being merged**, and any commit
after the rehearsal voids it. **Every merge into `dev` is followed by a
release-bot version bump**, so the head moves twice per unit of work — measured
2026-12-01, when `3830557` became `v0.71.5` and `8e7ec2a` became `v0.71.6`.
So `dev` has to be frozen for the rehearsal's duration, or the rehearsal has to
run immediately before the merge.
