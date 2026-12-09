#!/usr/bin/env just --justfile

# Notes:
# - Recipes annotated with [private] (or starting with _) aren't listed or callable from the CLI
# - Use the [script] annotation to allow multi-line scripts run by the shell set at the beginning
# - The @ toggles the printing of the command to the CLI before running it. [script] disables this by default
# - default recipe: If only `just` is run, then list the options in the order set in this file, not alphabetically
# - `just sync` runs `SYNC_VERIFY` (default `verify`) inside a sync worktree; nested `just` calls there inherit JUST_JUSTFILE /
#   JUST_WORKING_DIRECTORY from the sync script, so tooling always comes from this checkout.

set shell := ["zsh", "-uc"]
set dotenv-filename := "just.env"
set dotenv-load
set script-interpreter := ["zsh", "-u"]

# ------ Variables ------

# Tree being built/tested: the checkout containing cwd (a sync worktree during `just sync`).
repo_root := `git rev-parse --show-toplevel`
# Where this justfile and its scripts live. Always the primary checkout.
tools_root := justfile_directory()
call_dir := invocation_directory()
fork_remote := env_var_or_default("FORK_REMOTE", "origin")
fork_branch := env_var_or_default("FORK_BRANCH", "main")
upstream_remote := env_var_or_default("UPSTREAM_REMOTE", "upstream")
upstream_branch := env_var_or_default("UPSTREAM_BRANCH", "main")
upstream_url := env_var_or_default("UPSTREAM_URL", "")
node_version := trim(read(tools_root / ".nvmrc"))
chrome_debug_dir := repo_root / "build/debug/chrome-mv3"
firefox_debug_dir := repo_root / "build/debug/firefox"
privacy_script := tools_root / "scripts/check-privacy-invariants.sh"
with_node_script := tools_root / "scripts/with-node.sh"
activate_node_script := tools_root / "scripts/activate-node.sh"
sync_script := tools_root / "scripts/sync-via-worktree.sh"
sync_abort_script := tools_root / "scripts/sync-abort.sh"
browser_preflight_script := tools_root / "scripts/browser-test-preflight.js"
required_deps := env_var_or_default("REQUIRED_DEPS", "node npm")
required_envs := env_var_or_default("REQUIRED_ENVS", "")

# ------ Helper Recipes ------

[private]
@default:
    just --justfile {{ justfile() }} --list --unsorted
[private]
@exitone:
    echo "" && exit 1
[private]
@logerror msg:
    printf "{{ BOLD + UNDERLINE + RED }}🚨 {{ msg + NORMAL }}\n\n"
[private]
@logwarn msg:
    printf "{{ BOLD + YELLOW }}⚠️ {{ msg + NORMAL }}\n\n"
[private]
@loginfo msg:
    printf "{{ BLUE }}🔍 {{ msg + NORMAL }}\n"
[private]
@logsuccess msg:
    printf "{{ BOLD + GREEN }}✅ {{ msg + NORMAL }}\n"
[private]
@notify title msg sound="Pop":
    osascript -e 'display notification "{{ msg }}" with title "{{ title }}" sound name "{{ sound }}"'

[private]
[script]
testDep test_dep:
    printf "%*s> Confirming {{ test_dep }} is installed... " 2 ""
    whence -p {{ test_dep }} >/dev/null && just logsuccess "" || {
      just logerror "{{ test_dep }} not found!"
      just loginfo "Install Node.js {{ node_version }} (see .nvmrc) and ensure npm is on PATH."
      just exitone
    }
[private]
[script]
check-deps:
    set -e
    printf "\n{{ BOLD }}Checking required dependencies:{{ NORMAL }}\n"
    deps=( {{ required_deps }} )
    for dep ("$deps[@]") { just testDep "$dep" }

[private]
[script]
testEnv test_env:
    printf "%*s> Confirming {{ test_env }} is set... " 2 ""
    target="{{ test_env }}"
    [[ -n "${(P)target-}" ]] && just logsuccess "" || {
      just logerror "{{ test_env }} is not set!"
      just loginfo "Set {{ test_env }} in your environment before trying again."
      just exitone
    }
[private]
[script]
check-envs:
    set -e
    envs=( {{ required_envs }} )
    (( ${#envs[@]} == 0 )) && exit 0
    printf "\n{{ BOLD }}Checking required environment variables:{{ NORMAL }}\n"
    for env_var ("$envs[@]") { just testEnv "$env_var" }

[private]
[script]
check-node verbose="":
    set -euo pipefail
    source "{{ activate_node_script }}"
    if [[ -n "{{ verbose }}" ]]; then
        just logsuccess "Node OK ($(node -v))."
    fi

# ------ Tooling Scripts ------

[private]
[script]
print-load-instructions:
    printf "\n{{ BOLD }}Load extension (debug build):{{ NORMAL }}\n\n"
    printf "{{ BOLD }}Chrome (MV3){{ NORMAL }}\n"
    printf "  chrome://extensions → Developer mode → Load unpacked\n"
    printf "  → {{ BLUE }}{{ chrome_debug_dir }}/{{ NORMAL }}\n\n"
    printf "{{ BOLD }}Firefox{{ NORMAL }}\n"
    printf "  about:debugging#/runtime/this-firefox → Load Temporary Add-on\n"
    printf "  → {{ BLUE }}{{ firefox_debug_dir }}/manifest.json{{ NORMAL }}\n\n"
    printf "Disable the store Dark Reader first to avoid conflicts.\n\n"

[private]
[script]
print-release-artifacts:
    printf "\n{{ BOLD }}Release artifacts:{{ NORMAL }}\n"
    printf "  {{ BLUE }}{{ repo_root }}/build/release/darkreader-chrome-mv3.zip{{ NORMAL }}\n"
    printf "  {{ BLUE }}{{ repo_root }}/build/release/darkreader-firefox.xpi{{ NORMAL }}\n\n"

[private]
[script]
build-release-run:
    set -euo pipefail
    "{{ with_node_script }}" npm run build:chrome-mv3
    "{{ with_node_script }}" npm run build:firefox

[private]
[script]
build-debug:
    set -euo pipefail
    "{{ with_node_script }}" npm run debug -- --chrome-mv3 --firefox

[private]
[script]
check:
    set -euo pipefail
    "{{ with_node_script }}" npm run lint
    "{{ with_node_script }}" npx tsc --noEmit -p src/tsconfig.json

[private]
[script]
check-privacy:
    set -euo pipefail
    bg="{{ chrome_debug_dir }}/background/index.js"
    manifest="{{ chrome_debug_dir }}/manifest.json"
    if [[ ! -f "$bg" || ! -f "$manifest" ]]; then
        just logerror "Debug build missing. Run 'just build debug' first."
        just exitone
    fi
    "{{ privacy_script }}" "$bg" "$manifest"
    just logsuccess "Privacy invariants passed"

# ------ CLI Recipes ------

# Verbose environment doctor: deps + envs + Node/.nvmrc
doctor: check-deps check-envs
    @just check-node verbose=1

# Release build (default); debug or all for unpacked local loading
[script]
build target="": doctor
    set -euo pipefail
    case "{{ target }}" in
      ""|release)
        just build-release-run
        just print-release-artifacts
        just logsuccess "Release build complete"
        ;;
      debug)
        just build-debug
        just print-load-instructions
        just logsuccess "Debug build complete"
        ;;
      all)
        "{{ with_node_script }}" npm run debug
        just print-load-instructions
        just logsuccess "Debug build (all platforms) complete"
        ;;
      *)
        just logerror "Unknown build target: {{ target }} (expected: debug, all, release)"
        just exitone
        ;;
    esac

# Browser harness preflight: ports 8891-8894, test build, manifest CSP (no browser launch)
[script]
test-browser-preflight product="chrome-mv3": doctor
    set -euo pipefail
    "{{ with_node_script }}" node "{{ browser_preflight_script }}" "{{ product }}"

# Run test suites (default: all)
[script]
test suite="all": doctor
    set -euo pipefail
    case "{{ suite }}" in
      all)     "{{ with_node_script }}" npm run test:all ;;
      unit)    "{{ with_node_script }}" npm run test:unit ;;
      inject)  "{{ with_node_script }}" npm run test:inject ;;
      browser) "{{ with_node_script }}" npm run test:browser ;;
      *)
        just logerror "Unknown test suite: {{ suite }} (expected: unit, inject, browser, all)"
        just exitone
        ;;
    esac

# Lint, typecheck, all tests, debug build, and privacy checks
[script]
verify: doctor
    set -euo pipefail
    just loginfo "Running full verification gate..."
    just loginfo "Lint + typecheck"
    just check
    just loginfo "Tests"
    just test
    just loginfo "Debug build"
    just build-debug
    just loginfo "Privacy invariants"
    just check-privacy
    just logsuccess "Verification complete"

# Sync FORK_BRANCH with upstream into a new verified sync/* branch (main and current branch untouched). Re-run to resume; SYNC_VERIFY picks the gate.
[script]
sync: doctor
    set -euo pipefail
    export FORK_REMOTE="{{ fork_remote }}" FORK_BRANCH="{{ fork_branch }}"
    export UPSTREAM_REMOTE="{{ upstream_remote }}" UPSTREAM_BRANCH="{{ upstream_branch }}" UPSTREAM_URL="{{ upstream_url }}"
    "{{ sync_script }}"

# Discard an in-progress sync (worktree + sync/* branch). `orphans` also deletes sync/* branches with no worktree. main is never modified.
[script]
sync-abort scope="":
    set -euo pipefail
    "{{ sync_abort_script }}" {{ scope }}

# Regression suite for the sync scripts (throwaway local repos, stub gate; no network or Node). Run after changing scripts/sync-*.sh.
[script]
test-sync:
    set -euo pipefail
    "{{ tools_root / "scripts/test-sync.sh" }}"

# Apply your local .gitignore template, keeping this repo's own entries at the bottom (re-runnable)
[script]
gitignore:
    set -euo pipefail
    template="${GITIGNORE_TEMPLATE:-$HOME/.config/git/clean.gitignore}"
    marker="# ---- Repo-specific entries (kept by 'just gitignore') ----"
    target="{{ repo_root }}/.gitignore"
    if [[ ! -f "$template" ]]; then
        just logerror "Template not found: $template"
        just loginfo "Set GITIGNORE_TEMPLATE in just.env to your clean.gitignore."
        just exitone
    fi
    tmp="$(mktemp)"
    trap 'rm -f "$tmp" "$tmp.local"' EXIT
    # Repo-specific part: everything after the marker once applied; on first run, the
    # existing entries the template does not already contain (with their section comments).
    if [[ -f "$target" ]] && grep -qxF "$marker" "$target"; then
        sed -n "/^${marker//\//\\/}\$/,\$p" "$target" | tail -n +2 >| "$tmp.local"
    elif [[ -f "$target" ]]; then
        awk -v tpl="$template" '
          BEGIN { while ((getline l < tpl) > 0) seen[l] = 1 }
          /^[[:space:]]*$/ { pend = ""; next }
          /^#/             { pend = pend $0 "\n"; next }
          !($0 in seen)    { if (pend != "" && n++) print ""; printf "%s%s\n", pend, $0; pend = ""; seen[$0] = 1; next }
                           { pend = "" }
        ' "$target" >| "$tmp.local"
    else
        : >| "$tmp.local"
    fi
    # `just sync` creates .sync-worktrees/; it must always stay ignored.
    grep -qxF '.sync-worktrees/' "$tmp.local" || printf '\n# Ephemeral upstream sync worktrees\n.sync-worktrees/\n' >> "$tmp.local"
    { cat "$template"; printf '\n%s\n' "$marker"; cat "$tmp.local" } >| "$tmp"
    \cp -f "$tmp" "$target"
    just logsuccess "Wrote $target (template + $(grep -vc '^[[:space:]]*\(#\|$\)' "$tmp.local") repo-specific entries)"

# Install npm dependencies after clone or package-lock changes
[script]
install: doctor
    set -euo pipefail
    "{{ with_node_script }}" npm install

# MV3 debug rebuild on file changes
[script]
watch: doctor
    set -euo pipefail
    just print-load-instructions
    printf "\n{{ BOLD + BLUE }}👀 MV3 debug watch started (Press Ctrl+C to stop)...{{ NORMAL }}\n"
    "{{ with_node_script }}" npm run debug:watch:mv3 2>&1 | while read -r line; do
      print -r -- "$line"
      [[ "$line" == *"MISSION FAILED!"* ]] && just notify "Dark Reader Watch" "Build error — check terminal." "Basso"
    done
