---
name: next
description: Continue the Notch Sixty v1 program plan. The main session acts as a thin coordinator - each slice is built by the slice-builder agent in a fresh context, then merged here when CI is green if it is low-risk.
argument-hint: "[epic, e.g. E6]"
disable-model-invocation: true
model: sonnet
effort: low
---

Continue the v1 program plan. Target: $ARGUMENTS (if empty, read the Status blocks of `docs/epics/E*.md`, as in step 1, and pick per the Execution order).
The owner does not use git directly: do every git and GitHub step and explain anything that
needs their action in plain words.

You are the coordinator. Keep this conversation small: do not read source files, plans or logs
yourself beyond what the steps below name. All building happens in subagents.

**Speed-mode trial (owner, 3 Dec 2026).** Run `ci/speed_mode.sh` first. If it prints `off`,
ignore this whole block and follow steps 0-6 as written. If it prints `on`, these rules replace
the matching parts of steps 4 and 5:

- **Overnight runs.** If $ARGUMENTS contains `overnight`, drop that word (any epic left in it
  is the target) and: if the trial is `off`, reply "Speed-mode trial over; nothing done" and stop.
  Take the lock: `mkdir /tmp/n60-next-overnight.lock 2>/dev/null` (if it exists and is older than
  3 hours, `rm -rf` it and take it again; if it exists and is newer, reply "Previous run still
  going" and stop). Remove the lock as your last action, on every path. Work only in the main
  checkout on `main`; if it has tracked changes or is on another branch, leave it, report it
  and stop (the owner may be working there).
- **Sweep first.** At step 0 and after each slice, list open PRs with
  `gh pr list --author @me --json number,title,labels` and merge every one that is green
  (`gh pr checks <n>` all pass) and eligible below. Do not `--watch` a CI run; open the next
  slice instead and catch green PRs on the next sweep.
- **Eligible for merge on green**, even with `needs-owner`: a slice PR (not an epic plan or
  plan-approval PR) whose body has no "Needs your decision" or `open-question` gap, whose
  realtime-reviewer verdict (when it touches engine code) is a pass, and whose
  `gh pr diff <n> --name-only` touches none of: `AGENTS.md`, `CLAUDE.md`, `.claude/`,
  `.github/`, `ci/speed_mode.sh`, `Package*`, `*Package.resolved`, `THIRD_PARTY_NOTICES.md`,
  `docs/PROVENANCE.md`, `NotchSixty/State/LiveTreatmentArm.swift`, `*PermitStore*.swift`,
  `NotchSixty/State/ActiveQuietZoneController.swift`,
  `NotchSixty/State/MIMOTreatmentController.swift`; and `gh pr diff <n> | grep -c
  MACOSX_DEPLOYMENT_TARGET` is 0. A PR that arms or authorises live ANC or MIMO, or removes a
  user-visible feature, is never eligible. Everything else waits for the owner as before.
- **How to merge one.** `gh pr edit <n> --add-label speed-merged`, then
  `gh pr comment <n> --body "Merged on green during the speed-mode trial; owner reviews after merge."`,
  then `gh pr merge <n> --squash --delete-branch`. If CI is red, use step 4's fix rounds.
- **Limits.** Stop after eight PRs in this run (merged or waiting) or five open `needs-owner`
  PRs that are not eligible, instead of four and two.
- **Report.** Add one line listing the PRs merged under `speed-merged` in this run.

0. **Sync.** If the current branch is `main` and `git status --porcelain` shows no tracked
   changes, run `git pull --ff-only origin main`. If that changed `CLAUDE.md` or `.claude/`,
   tell the owner to restart the session and stop. If not on `main`, report the branch and its
   last commit and ask whether to continue there or return to `main`.
   **Red nightly (owner, 11 Nov 2026).** Check the latest nightly with
   `gh run list --workflow macos-full.yml --branch main --event schedule --limit 1`. If it
   failed and no fix has merged since, the work for this session is fixing it (branch
   `e1/fix-nightly-<cause>`); do not start another slice first.
1. **Pick the work.** Read the order with
   `sed -n '/^## Execution order/,/^## Phase 1/p' docs/PROGRAM_PLAN.md` (or use the epic in
   $ARGUMENTS). Take the first epic in that order with open slices whose dependencies are met,
   and read only its Status with `grep -n -A7 '^\*\*Status\|^## Status' docs/epics/<EPIC>.md` (epic files use either form). Pick the
   next slice; slice-builder sizes the PR and may fold in the following small slice. Say what
   you picked in one sentence.
2. **Plan a new epic with epic-planner.** If `docs/epics/<EPIC>.md` does not exist, start the
   epic-planner agent with the epic ID, report the PR link and open questions, and pick
   independent work as in step 4 (`needs-owner`) while the plan waits.
3. **Build it in a fresh context.** Start the slice-builder agent with: the epic ID, the slice
   name(s), one sentence of intent, and any owner decision from this session that affects it. Wait for its summary. Do not repeat its work.
   While `ci/speed_mode.sh` prints `on` (owner, 3 Dec 2026), start slice-builder with
   `model: "opus"` when the slice changes `core/`, `NotchSixty/Audio/` or anything called from
   an audio callback; other slices stay on Sonnet.
   - A hand-back with no `## Gaps` section is rejected: resume the same slice-builder (SendMessage)
     to add it, record the gaps in the epic file and the PR body, and push.
   - Never pick up a `scoped` gap on its own. It runs only when its owning slice comes up in
     written order, or when the owner names it (for example "fix G3"). Gaps with an
     `open-question` block ticking the owning slice and block flag-graduation and ship slices. Epics end by graduating their flag (default on), never by removing it; removal is the FC phase after E22.
   - "NEEDS PLAN": the slice's approach is not recorded; start epic-planner for that epic as in
     step 2.
   - "BLOCKED": report the failure in two lines and stop.
4. **Merge or hand over.**
   - `needs-owner`: note the PR link and why it needs the owner, and do not wait. Go back to
     step 1 and pick the next slice that does not depend on any open `needs-owner` PR and will
     not touch the same files (look further down the Execution order if needed; branch from
     `main`, never from an unmerged branch). Stop when two `needs-owner` PRs are open.
   - `low-risk`: run `gh pr checks <number> --watch --fail-fast` (Bash timeout 600000). If
     green, `gh pr merge <number> --squash --delete-branch`. If red, run
     `gh run view <run-id> --log-failed | tail -60`, resume the same slice-builder (SendMessage
     to it) with the failing lines to fix and push, then wait again. At most two fix rounds.
5. **Continue.** After a merge: `git switch main && git pull --ff-only origin main`, then back
   to step 1. Stop after four PRs in this session (merged or waiting), two open `needs-owner`
   PRs, a plan approval, bench work, a phase gate, or a block.
6. **Report** at the end: one line per PR (number, title, merged or waiting), every
   `open-question` gap (epic, G-number, the question) so the owner can answer them, and anything
   the owner must do.

When the owner says a `needs-owner` PR is merged, sync and continue from step 1.
