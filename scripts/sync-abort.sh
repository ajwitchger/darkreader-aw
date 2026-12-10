#!/usr/bin/env zsh
# Discard in-progress sync worktrees and their sync/* branches. Never touches the fork branch.
# Usage: sync-abort.sh [orphans]
#   orphans  also delete sync/* branches that have no worktree (e.g. verified syncs kept for review)
set -euo pipefail

script_dir="$(cd "$(dirname "${(%):-%x}")" && pwd)"
# shellcheck disable=SC1091
source "$script_dir/sync-lib.sh"

scope="${1:-}"
if [[ -n "$scope" && "$scope" != "orphans" ]]; then
    sync_log_error "Unknown argument '$scope' (expected: orphans)"
    exit 1
fi

tools_root="$(sync_tools_root "$script_dir")"
removed=0

# Worktrees are often detached (paused rebase), so map each worktree back to its
# sync/* branch by path instead of asking the worktree which branch it is on.
sync_branches="$(git -C "$tools_root" for-each-ref --format='%(refname:short)' refs/heads/sync/)"

for wt in "$(sync_worktree_root "$tools_root")"/*(N/); do
    branch=""
    for candidate in ${(f)sync_branches}; do
        if [[ "$(sync_worktree_path_for_branch "$tools_root" "$candidate")" == "$wt" ]]; then
            branch="$candidate"
        fi
    done
    git -C "$tools_root" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
    if [[ -n "$branch" ]]; then
        git -C "$tools_root" branch -D "$branch" >/dev/null
    fi
    sync_log "Removed sync worktree $wt${branch:+ and branch $branch}"
    removed=1
done

git -C "$tools_root" worktree prune

if [[ "$scope" == "orphans" ]]; then
    # Branches still checked out in a worktree are never orphans.
    checked_out="$(git -C "$tools_root" worktree list --porcelain | sed -n 's|^branch refs/heads/||p')"
    for candidate in ${(f)"$(git -C "$tools_root" for-each-ref --format='%(refname:short)' refs/heads/sync/)"}; do
        if (( ${${(f)checked_out}[(Ie)$candidate]} )); then
            continue
        fi
        git -C "$tools_root" branch -D "$candidate" >/dev/null
        sync_log "Deleted orphaned branch $candidate"
        removed=1
    done
fi

if (( removed == 0 )); then
    sync_log "No sync in progress."
else
    sync_log "✅ Sync discarded."
fi
