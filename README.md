# Audiobook → NotebookLM Audio Overview

Automates: create a NotebookLM notebook, add an audiobook summary as a **source**,
generate an **Audio Overview** steered by your prompt, and download the MP3.

`run.sh` is the whole pipeline. It is written to be **safe about the CLI's
changing flags**: every flag it uses is verified against the tool's live `--help`
at run time, and it aborts (printing the help) rather than guessing.

## Prerequisites

**Environment / network** — the tool talks to GitHub and Google, so run this where
outbound access to both is allowed:
- `github.com` (to `pip install` the CLI from its latest release tag)
- `notebooklm.google.com` (to drive NotebookLM)

> A locked-down cloud sandbox typically **blocks** both of these and has no browser,
> so run this on a machine with normal internet — ideally the same machine where you
> captured `storage_state.json`, so the cookies match a trusted IP.

**Tooling** — `python3` + `pip`, `jq`, `curl`.

**Input files** — drop these three into this directory (they are **not** committed;
see `.gitignore`):

| File                 | Role                                                                 |
| -------------------- | -------------------------------------------------------------------- |
| `summary.md`         | Content the audio is based on — added as a NotebookLM **source**.    |
| `prompt.txt`         | Your steering instructions — passed via `--prompt-file` (not a source). |
| `storage_state.json` | Your pre-authenticated NotebookLM session cookies.                   |

## Run

```bash
./run.sh              # English audio (default)
LANG_CODE=ja ./run.sh # Japanese audio
```

Output: `./output/audio_summary.mp3` (absolute path + size are printed at the end).

### Options (environment variables)

| Var             | Default              | Meaning                                             |
| --------------- | -------------------- | --------------------------------------------------- |
| `LANG_CODE`     | `en`                 | Audio language (`en` or `ja`).                      |
| `NOTEBOOK_TITLE`| derived from summary | Override the notebook title.                        |
| `FRESH`         | `0`                  | `1` = always make a new notebook (avoids the one-overview-per-notebook limit). |
| `POLL_INTERVAL` | `15`                 | Seconds between status polls.                       |
| `SOURCE_TIMEOUT`| `720`                | Max seconds to wait for the source to become READY. |
| `AUDIO_TIMEOUT` | `1800`               | Max seconds to wait for the audio task to COMPLETE. |
| `FORCE_INSTALL` | `0`                  | `1` = reinstall the CLI even if already present.    |

## What it does (steps)

1. Resolve the **latest release tag** of `teng-lin/notebooklm-py` and
   `pip install` it (never `main`; aborts if no tag resolves).
2. Copy `storage_state.json` → `~/.notebooklm/` and run `notebooklm auth check`
   (fallback `status`). **Stops** if not authenticated (cookies invalid/expired).
3. Verify the flags it uses (`--json`, `--prompt-file`, `--language`) exist in the
   installed CLI's `--help`; abort with the help text if any are missing.
4. Create notebook `Audiobook - <title derived from summary.md>`.
5. Add `summary.md` as a source; poll until status is `READY`.
6. Generate the Audio Overview with `--prompt-file prompt.txt --language <lang>`;
   capture the `task_id`.
7. Poll the task until `COMPLETE`.
8. Download to `./output/audio_summary.mp3`; print absolute path + byte size + type.

On any failure it prints the exact command, the full error, and the relevant
`--help` — it never silently retries with guessed flags.

## Note on the CLI's exact flags

The CLI could not be installed in the environment where this scaffold was written
(GitHub was blocked), so subcommand/flag names in `run.sh` follow the documented
usage (`--prompt-file`, `--language`, `--json`) and common patterns. The
`require_flag` preflight (step 3) is the safeguard: at run time it confirms each
flag against the real `--help` and fails loudly if the CLI has diverged, so you
adjust `run.sh` deliberately instead of running on guesses.
