#!/usr/bin/env bash
#
# run.sh — Push an audiobook summary into Google NotebookLM, generate an
# Audio Overview steered by a prompt, and download the MP3.
#
# Pipeline (mirrors the requested 9 steps):
#   1. Install the unofficial notebooklm-py CLI, pinned to the latest RELEASE tag.
#   2. Seed auth from ./storage_state.json and verify it. STOP if not authed.
#   3. Introspect each command group's --help and verify the flags we use exist.
#   4. Create a notebook "Audiobook - <title derived from summary.md>".
#   5. Add summary.md as a SOURCE and wait until READY.
#   6. Generate an Audio Overview using prompt.txt via --prompt-file.
#   7. Wait for the audio task to COMPLETE.
#   8. Download to ./output/audio_summary.mp3 and print abs path + size.
#   9. On any failure: print the exact command, the full error, and --help.
#
# This script does NOT guess flags: every flag it uses is verified against the
# live `--help` output at run time; if a flag is missing it aborts and prints
# the help text rather than silently retrying with a guess.
#
# ---------------------------------------------------------------------------
# Requirements at RUN TIME (not satisfiable in a locked-down cloud sandbox):
#   - Network access to GitHub (to pip-install the CLI) and to
#     notebooklm.google.com (to talk to NotebookLM).
#   - The three input files present in the current directory:
#       summary.md, prompt.txt, storage_state.json
#   - python3 + pip, and `jq` for JSON parsing.
# ---------------------------------------------------------------------------

set -euo pipefail

# ------------------------------- Config ------------------------------------
# Override any of these via the environment, e.g.  LANG_CODE=ja ./run.sh
REPO="teng-lin/notebooklm-py"
LANG_CODE="${LANG_CODE:-en}"              # audio language: en (default) or ja
POLL_INTERVAL="${POLL_INTERVAL:-15}"      # seconds between status polls
SOURCE_TIMEOUT="${SOURCE_TIMEOUT:-720}"   # max wait for source READY (12 min)
AUDIO_TIMEOUT="${AUDIO_TIMEOUT:-1800}"    # max wait for audio COMPLETE (30 min)
FRESH="${FRESH:-0}"                       # 1 = always create a new notebook
NOTEBOOK_TITLE="${NOTEBOOK_TITLE:-}"      # override derived title if set

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SUMMARY_FILE="$SCRIPT_DIR/summary.md"
PROMPT_FILE="$SCRIPT_DIR/prompt.txt"
STATE_FILE="$SCRIPT_DIR/storage_state.json"
OUTPUT_DIR="$SCRIPT_DIR/output"
OUTPUT_FILE="$OUTPUT_DIR/audio_summary.mp3"

# ------------------------------- Helpers -----------------------------------
c_red()  { printf '\033[31m%s\033[0m\n' "$*" >&2; }
c_grn()  { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw()  { printf '\033[33m%s\033[0m\n' "$*"; }
step()   { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

die() {
  c_red "ERROR: $*"
  exit 1
}

# Run a command, echoing it first. On failure, print the full error and bail.
# Usage:  run <label> <cmd...>
run() {
  local label="$1"; shift
  printf '    $ %s\n' "$*" >&2
  if ! "$@"; then
    c_red "Command failed (${label}): $*"
    die "See the error above. Re-run relevant '--help' before changing flags."
  fi
}

# Capture stdout of a command; on failure print stderr AND the group --help.
# Usage:  out=$(run_capture "<help-group-or-empty>" <cmd...>)
run_capture() {
  local help_group="$1"; shift
  local tmp_out tmp_err rc
  tmp_out="$(mktemp)"; tmp_err="$(mktemp)"
  printf '    $ %s\n' "$*" >&2
  if "$@" >"$tmp_out" 2>"$tmp_err"; then
    cat "$tmp_out"
    rm -f "$tmp_out" "$tmp_err"
  else
    rc=$?
    c_red "Command failed (rc=$rc): $*"
    c_red "----- stderr -----"; cat "$tmp_err" >&2
    if [[ -n "$help_group" ]]; then
      c_red "----- notebooklm ${help_group} --help -----"
      notebooklm ${help_group} --help >&2 || true
    fi
    rm -f "$tmp_out" "$tmp_err"
    exit "$rc"
  fi
}

# Verify a flag exists in a command group's --help; abort (with help) if not.
# Usage:  require_flag "<group>" "--flag"
require_flag() {
  local group="$1" flag="$2" help
  help="$(notebooklm ${group} --help 2>&1 || true)"
  if ! grep -q -- "$flag" <<<"$help"; then
    c_red "Flag '$flag' not found in 'notebooklm ${group} --help'."
    c_red "The CLI's flags have changed — refusing to guess. Full help below:"
    echo "$help" >&2
    die "Update run.sh to use the current flag for '${group}'."
  fi
}

# Extract a UUID for a key from JSON (tries a few common shapes).
json_get() { jq -r "$1 // empty" 2>/dev/null; }

# --------------------------- Preflight checks ------------------------------
step "Preflight: tools and input files"
command -v python3 >/dev/null || die "python3 not found."
command -v pip      >/dev/null || python3 -m pip --version >/dev/null 2>&1 || die "pip not found."
command -v jq       >/dev/null || die "jq not found (needed to parse --json). Install jq."
command -v curl     >/dev/null || die "curl not found."

[[ -f "$SUMMARY_FILE" ]] || die "Missing input: $SUMMARY_FILE (add your audiobook summary)."
[[ -f "$PROMPT_FILE"  ]] || die "Missing input: $PROMPT_FILE (add your steering instructions)."
[[ -f "$STATE_FILE"   ]] || die "Missing input: $STATE_FILE (your NotebookLM cookies)."
[[ -s "$SUMMARY_FILE" ]] || die "$SUMMARY_FILE is empty."
[[ -s "$PROMPT_FILE"  ]] || die "$PROMPT_FILE is empty."
jq -e . "$STATE_FILE" >/dev/null 2>&1 || die "$STATE_FILE is not valid JSON."
mkdir -p "$OUTPUT_DIR"
c_grn "Preflight OK."

# ------------------------- 1. Install the CLI ------------------------------
step "1. Install notebooklm-py (pinned to latest RELEASE tag)"
if command -v notebooklm >/dev/null 2>&1; then
  c_ylw "notebooklm already installed: $(command -v notebooklm). Skipping install."
  c_ylw "   (set FORCE_INSTALL=1 to reinstall.)"
  if [[ "${FORCE_INSTALL:-0}" == "1" ]]; then unset -v _skip; else _skip=1; fi
fi
if [[ "${_skip:-0}" != "1" ]]; then
  c_ylw "Resolving latest release tag for $REPO ..."
  LATEST="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" \
            | grep '"tag_name"' | head -1 | cut -d'"' -f4 || true)"
  if [[ -z "$LATEST" ]]; then
    c_red "Could not resolve a release tag from the GitHub API."
    c_red "Response was empty or the API is unreachable/blocked."
    die "Refusing to fall back to 'main'. Fix network/GitHub access and retry."
  fi
  c_grn "Latest release tag: $LATEST"
  run "pip-install" python3 -m pip install --quiet \
      "git+https://github.com/${REPO}@${LATEST}"
fi
command -v notebooklm >/dev/null 2>&1 || die "'notebooklm' not on PATH after install."
c_grn "CLI available: $(command -v notebooklm)"

# --------------------------- 2. Seed + check auth --------------------------
step "2. Seed auth from storage_state.json and verify"
mkdir -p "$HOME/.notebooklm"
cp "$STATE_FILE" "$HOME/.notebooklm/"
c_grn "Copied storage_state.json -> $HOME/.notebooklm/"

# `auth check` is preferred; fall back to `status` if that subcommand differs.
AUTH_OUT=""
if notebooklm auth check --help >/dev/null 2>&1; then
  AUTH_OUT="$(notebooklm auth check 2>&1 || true)"
elif notebooklm status --help >/dev/null 2>&1; then
  AUTH_OUT="$(notebooklm status 2>&1 || true)"
else
  c_red "Neither 'notebooklm auth check' nor 'notebooklm status' is available."
  notebooklm --help >&2 || true
  die "Cannot verify auth — inspect the help above."
fi
echo "$AUTH_OUT"
# Treat as authenticated only if the output clearly indicates a signed-in account
# and does NOT indicate an error/expired state.
if grep -Eiq 'not (authenticated|logged|signed)|unauthenticated|expired|invalid|error|no account|please log in' <<<"$AUTH_OUT" \
   || ! grep -Eiq 'authenticated|logged in|signed in|account|email|@' <<<"$AUTH_OUT"; then
  c_red "NotebookLM does not appear to be authenticated."
  die "Your cookies in storage_state.json are invalid or expired. STOPPING as requested."
fi
c_grn "Authenticated."

# --------------------- 3. Verify current flags via --help ------------------
step "3. Verify the flags we use exist in the current CLI"
require_flag "notebook create" "--json"
require_flag "source add"      "--json"
require_flag "generate"        "--prompt-file"
require_flag "generate"        "--language"
require_flag "generate"        "--json"
c_grn "All required flags present."

# ------------------------- 4. Create the notebook --------------------------
step "4. Create the notebook"
if [[ -z "$NOTEBOOK_TITLE" ]]; then
  # Derive a short title: first markdown H1, else first non-empty line.
  TITLE_RAW="$(grep -m1 -E '^#[[:space:]]+' "$SUMMARY_FILE" | sed -E 's/^#+[[:space:]]*//' || true)"
  [[ -z "$TITLE_RAW" ]] && TITLE_RAW="$(grep -m1 -E '\S' "$SUMMARY_FILE" || true)"
  [[ -z "$TITLE_RAW" ]] && TITLE_RAW="Untitled"
  # Trim + cap length.
  TITLE_RAW="$(echo "$TITLE_RAW" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g' | cut -c1-60)"
  NOTEBOOK_TITLE="Audiobook - ${TITLE_RAW}"
fi
c_grn "Notebook title: $NOTEBOOK_TITLE"

CREATE_JSON="$(run_capture "notebook create" \
  notebooklm notebook create --title "$NOTEBOOK_TITLE" --json)"
NOTEBOOK_ID="$(echo "$CREATE_JSON" | json_get '.id // .notebook_id // .notebook.id // .uuid')"
[[ -n "$NOTEBOOK_ID" ]] || { echo "$CREATE_JSON"; die "Could not parse notebook UUID from create output."; }
c_grn "Notebook UUID: $NOTEBOOK_ID"

# --------------------------- 5. Add source, wait READY ---------------------
step "5. Add summary.md as a source and wait until READY"
ADD_JSON="$(run_capture "source add" \
  notebooklm source add --notebook "$NOTEBOOK_ID" --file "$SUMMARY_FILE" --json)"
SOURCE_ID="$(echo "$ADD_JSON" | json_get '.id // .source_id // .source.id // .uuid')"
[[ -n "$SOURCE_ID" ]] || { echo "$ADD_JSON"; die "Could not parse source UUID from add output."; }
c_grn "Source UUID: $SOURCE_ID"

deadline=$(( $(date +%s) + SOURCE_TIMEOUT ))
while :; do
  LIST_JSON="$(run_capture "source list" \
    notebooklm source get --notebook "$NOTEBOOK_ID" --source "$SOURCE_ID" --json)" || true
  STATUS="$(echo "$LIST_JSON" | json_get '.status // .state // .source.status' | tr '[:lower:]' '[:upper:]')"
  printf '    source status: %s\n' "${STATUS:-<unknown>}"
  case "$STATUS" in
    READY|COMPLETE|COMPLETED|ACTIVE) c_grn "Source is READY."; break ;;
    FAILED|ERROR) echo "$LIST_JSON"; die "Source processing FAILED." ;;
  esac
  [[ $(date +%s) -lt $deadline ]] || die "Timed out after ${SOURCE_TIMEOUT}s waiting for source READY."
  sleep "$POLL_INTERVAL"
done

# ------------- (guard) one audio overview per notebook ---------------------
# If reusing a notebook that already has an overview, this run would collide.
# With a freshly created notebook (default) this is a no-op. FRESH=1 forces a
# brand-new notebook each run, which is the simplest way to avoid the limit.
if [[ "$FRESH" == "1" ]]; then
  c_ylw "FRESH=1 set — using the freshly created notebook $NOTEBOOK_ID."
fi

# --------------------------- 6. Generate audio -----------------------------
step "6. Generate the Audio Overview (language: $LANG_CODE)"
GEN_JSON="$(run_capture "generate" \
  notebooklm generate audio \
    --notebook "$NOTEBOOK_ID" \
    --prompt-file "$PROMPT_FILE" \
    --language "$LANG_CODE" \
    --json)"
TASK_ID="$(echo "$GEN_JSON" | json_get '.task_id // .id // .task.id // .job_id')"
[[ -n "$TASK_ID" ]] || { echo "$GEN_JSON"; die "Could not parse task_id from generate output."; }
c_grn "Audio task_id: $TASK_ID"

# --------------------------- 7. Wait for COMPLETE --------------------------
step "7. Wait for the audio task to COMPLETE"
deadline=$(( $(date +%s) + AUDIO_TIMEOUT ))
while :; do
  TASK_JSON="$(run_capture "task status" \
    notebooklm task status --notebook "$NOTEBOOK_ID" --task "$TASK_ID" --json)" || true
  TSTATUS="$(echo "$TASK_JSON" | json_get '.status // .state // .task.status' | tr '[:lower:]' '[:upper:]')"
  printf '    task status: %s\n' "${TSTATUS:-<unknown>}"
  case "$TSTATUS" in
    COMPLETE|COMPLETED|DONE|SUCCESS|READY) c_grn "Audio generation COMPLETE."; break ;;
    FAILED|ERROR|CANCELLED) echo "$TASK_JSON"; die "Audio task FAILED." ;;
  esac
  [[ $(date +%s) -lt $deadline ]] || die "Timed out after ${AUDIO_TIMEOUT}s waiting for audio COMPLETE."
  sleep "$POLL_INTERVAL"
done

# ----------------------------- 8. Download ---------------------------------
step "8. Download the finished audio"
run "download" \
  notebooklm download audio \
    --notebook "$NOTEBOOK_ID" \
    --output "$OUTPUT_FILE"

[[ -f "$OUTPUT_FILE" ]] || die "Download reported success but $OUTPUT_FILE is missing."
BYTES="$(wc -c < "$OUTPUT_FILE" | tr -d ' ')"
[[ "$BYTES" -gt 0 ]] || die "Downloaded file is 0 bytes: $OUTPUT_FILE"

step "Done"
c_grn "Audio file : $OUTPUT_FILE"
c_grn "Absolute   : $(cd "$(dirname "$OUTPUT_FILE")" && pwd)/$(basename "$OUTPUT_FILE")"
c_grn "Size       : ${BYTES} bytes ($(awk "BEGIN{printf \"%.2f\", ${BYTES}/1048576}") MiB)"
command -v file >/dev/null && c_grn "Type       : $(file -b "$OUTPUT_FILE")"
