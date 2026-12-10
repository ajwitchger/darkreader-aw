#!/usr/bin/env zsh
# Shared helpers for the `just sync` workflow.
# Sync never modifies FORK_BRANCH or the checkout's current branch. It builds a
# new sync/<FORK_BRANCH>-<upstream-sha> branch in a worktree under .sync-worktrees/.
set -euo pipefail

sync_log() {
    printf '%s\n' "$*"
}

sync_log_error() {
    printf '🚨 %s\n' "$*" >&2
}

# Directory of the primary checkout that holds these scripts (never a sync worktree).
sync_tools_root() {
    git -C "$1" rev-parse --show-toplevel
}

sync_worktree_root() {
    printf '%s/.sync-worktrees' "$1"
}

# sync/main-0e1f26bf -> <root>/.sync-worktrees/sync-main-0e1f26bf
sync_worktree_path_for_branch() {
    local tools_root="$1" branch="$2"
    printf '%s/%s' "$(sync_worktree_root "$tools_root")" "${branch//\//-}"
}

sync_is_rebase_in_progress() {
    local git_dir
    git_dir="$(git -C "$1" rev-parse --absolute-git-dir)"
    [[ -d "$git_dir/rebase-merge" || -d "$git_dir/rebase-apply" ]]
}

sync_is_merge_in_progress() {
    git -C "$1" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1
}

# A paused merge or rebase (the integration step of a sync).
sync_is_integration_in_progress() {
    sync_is_rebase_in_progress "$1" || sync_is_merge_in_progress "$1"
}
