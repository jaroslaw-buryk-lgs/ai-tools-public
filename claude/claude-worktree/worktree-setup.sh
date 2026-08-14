#!/usr/bin/env bash
# SessionStart hook: initialise a freshly created git worktree so it is build-
# and test-ready with no manual steps. It runs, in order:
#
#   1. `dvc pull`                — populate test data
#   2. copy `secrets/files/*`    — git-ignored certificates, from the MAIN checkout
#   3. `dotnet restore`          — a fresh worktree has no obj/, so builds that
#                                  use --no-restore need this first
#
# Wire it with `asyncRewake` (see settings.json), so it runs in the background
# and never delays session startup. It fires for every session but is
# deliberately inert unless BOTH of the following hold:
#   * the session is in a *linked* git worktree (not the main checkout)
#   * that worktree has not been set up already (sentinel file)
# Each step additionally skips itself when it does not apply — no `.dvc/`, no
# `secrets/files/` in the main checkout, no solution file, or the tool missing
# from PATH.
#
# Reporting: a background hook's stdout is not shown to anyone, so step output
# goes to .claude/worktree-setup.log and only the outcome is reported —
#   * success: one line on stdout (debug log only) and exit 0, i.e. silent;
#   * failure: one line on stderr and exit 2, which `asyncRewake` surfaces to
#     Claude as a system reminder. Still non-blocking: the session has already
#     started by then.
#
# Portable: paths are discovered via git, so it works in any clone or worktree
# on any OS.

set -uo pipefail

# --- Adjust these two if your repo differs ---------------------------------
SOLUTION_DIR="src"           # holds the solution to restore (*.slnx, else *.sln)
SECRETS_DIR="secrets/files"  # git-ignored files to copy from the main checkout
# ---------------------------------------------------------------------------

SENTINEL_REL=".claude/.worktree-setup-done"
LOG_REL=".claude/worktree-setup.log"

# 1. Must be inside a git working tree. Prefer the project directory Claude Code
#    resolved, so the result never depends on the process cwd; fall back to it.
WT=$(git -C "${CLAUDE_PROJECT_DIR:-.}" rev-parse --show-toplevel 2>/dev/null) \
  || WT=$(git rev-parse --show-toplevel 2>/dev/null) \
  || exit 0
[ -n "$WT" ] || exit 0

# 2. Locate the main checkout (first entry of `git worktree list`).
MAIN=$(git -C "$WT" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print substr($0,10); exit}')
[ -n "$MAIN" ] || exit 0

# 3. Only act in a *linked* worktree, never in the main checkout.
[ "$WT" != "$MAIN" ] || exit 0

# 4. Run once per worktree.
SENTINEL="$WT/$SENTINEL_REL"
[ -f "$SENTINEL" ] && exit 0

# Step output is verbose and useless in a system reminder, so it goes to a log.
LOG="$WT/$LOG_REL"
mkdir -p "$WT/.claude" && : > "$LOG" 2>/dev/null || LOG=/dev/null

summary=""
failed=0

# --- 1. dvc pull: populate test data ---------------------------------------
if [ ! -d "$WT/.dvc" ]; then
  summary="dvc not used in this repo, skipped"
elif ! command -v dvc >/dev/null 2>&1; then
  summary="dvc not on PATH, skipped"
elif (cd "$WT" && dvc pull) >>"$LOG" 2>&1; then
  summary="dvc pull OK"
else
  summary="dvc pull FAILED"
  failed=1
fi

# --- 2. Copy the git-ignored certificates from the main checkout ------------
# Existing non-empty files in the worktree are never overwritten. `cp -p`
# preserves modes: the payload is private keys, and some tools reject keys that
# a default umask left world-readable.
SRC="$MAIN/$SECRETS_DIR"
DST="$WT/$SECRETS_DIR"
copied=0
copy_failures=0
if [ ! -d "$SRC" ]; then
  summary="$summary; no $SECRETS_DIR in the main checkout, nothing to copy"
elif [ ! -r "$SRC" ]; then
  # Unreadable source would otherwise look like "nothing to copy" and latch.
  summary="$summary; $SECRETS_DIR in the main checkout is unreadable"
  failed=1
else
  while IFS= read -r -d '' f; do
    dst="$DST/${f#"$SRC/"}"
    [ -s "$dst" ] && continue
    if { mkdir -p "$(dirname "$dst")" && cp -p "$f" "$dst"; } >>"$LOG" 2>&1; then
      copied=$((copied + 1))
    else
      # A missing certificate is exactly the broken worktree this hook exists
      # to prevent, so never let it latch behind the sentinel.
      copy_failures=$((copy_failures + 1))
      failed=1
    fi
  done < <(find "$SRC" -type f ! -name '.gitkeep' -print0)
  summary="$summary; copied $copied file(s) from the main checkout's $SECRETS_DIR"
  if [ "$copy_failures" -gt 0 ]; then
    summary="$summary, $copy_failures FAILED to copy"
  fi
fi

# --- 3. dotnet restore -----------------------------------------------------
shopt -s nullglob
sln_matches=("$WT/$SOLUTION_DIR"/*.slnx "$WT/$SOLUTION_DIR"/*.sln)
shopt -u nullglob
SLN=${sln_matches[0]-}
if [ -z "$SLN" ]; then
  summary="$summary; no solution found, restore skipped"
elif ! command -v dotnet >/dev/null 2>&1; then
  summary="$summary; dotnet not on PATH, restore skipped"
elif (cd "$WT" && dotnet restore "$SLN") >>"$LOG" 2>&1; then
  summary="$summary; dotnet restore OK"
else
  summary="$summary; dotnet restore FAILED"
  failed=1
fi

# Sentinel only when nothing failed, so a failed step retries next session.
if [ "$failed" = "0" ]; then
  : > "$SENTINEL"
  # Nobody reads a background hook's stdout; this is for the debug log.
  echo "Worktree setup: $summary"
  exit 0
fi

# Exit 2 + stderr is the one channel a background hook has to Claude.
echo "Worktree setup: $summary; will retry next session (details: $LOG_REL)" >&2
exit 2
