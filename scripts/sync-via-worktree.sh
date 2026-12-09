#!/usr/bin/env zsh
# `just sync`: build a verified sync/<FORK_BRANCH>-<upstream-sha> branch.
# The upstream branch is merged into (SYNC_STRATEGY=merge, default) or the fork's commits are
# rebased onto it (SYNC_STRATEGY=rebase) inside a dedicated worktree, and the result is
# verified there. FORK_BRANCH and the current checkout are never modified.
# Re-run after resolving conflicts (or after a failed verify) to resume.
set -euo pipefail

script_dir="$(cd "$(dirname "${(%):-%x}")" && pwd)"
# shellcheck disable=SC1091
source "$script_dir/sync-lib.sh"

tools_root="$(sync_tools_root "$script_dir")"
FORK_REMOTE="${FORK_REMOTE:-origin}"
FORK_BRANCH="${FORK_BRANCH:?FORK_BRANCH not set (see just.env)}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:?UPSTREAM_REMOTE not set (see just.env)}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:?UPSTREAM_BRANCH not set (see just.env)}"
UPSTREAM_URL="${UPSTREAM_URL:-}"
# How upstream is integrated: merge (default; plain push, conflicts resolved once) or rebase (linear; publishing needs --force-with-lease).
SYNC_STRATEGY="${SYNC_STRATEGY:-merge}"
if [[ "$SYNC_STRATEGY" != "merge" && "$SYNC_STRATEGY" != "rebase" ]]; then
    sync_log_error "Unknown SYNC_STRATEGY '$SYNC_STRATEGY' (expected: merge or rebase)"
    exit 1
fi
# Gate run in the sync worktree (a recipe name from the justfile; may include args).
SYNC_VERIFY="${SYNC_VERIFY:-verify}"
# Dependencies (set either to empty to skip this step): a worktree reuses the primary's node_modules unless the lockfile differs, then it runs SYNC_INSTALL itself.
SYNC_LOCKFILE="${SYNC_LOCKFILE-package-lock.json}"
SYNC_INSTALL="${SYNC_INSTALL-npm ci}"

# ---- Upstream: fetch-only remote, removed again on exit if this run added it ----

added_upstream=0
cleanup() {
    if (( added_upstream )); then
        git -C "$tools_root" remote remove "$UPSTREAM_REMOTE" >/dev/null 2>&1 || true
        sync_log "Removed temporary fetch-only remote '$UPSTREAM_REMOTE'."
    fi
}
trap cleanup EXIT

if git -C "$tools_root" remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
    if [[ "$(git -C "$tools_root" remote get-url --push "$UPSTREAM_REMOTE")" != "DISABLE" ]]; then
        sync_log_error "Remote '$UPSTREAM_REMOTE' is pushable. Run: git remote set-url --push $UPSTREAM_REMOTE DISABLE"
        exit 1
    fi
else
    if [[ -z "$UPSTREAM_URL" ]]; then
        sync_log_error "Remote '$UPSTREAM_REMOTE' is not configured and UPSTREAM_URL is empty (set it in just.env)."
        exit 1
    fi
    git -C "$tools_root" remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
    git -C "$tools_root" remote set-url --push "$UPSTREAM_REMOTE" DISABLE
    added_upstream=1
    sync_log "Added fetch-only remote '$UPSTREAM_REMOTE' ($UPSTREAM_URL)."
fi

sync_log "🔍 Fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH..."
git -C "$tools_root" fetch --no-tags "$UPSTREAM_REMOTE" \
    "+refs/heads/${UPSTREAM_BRANCH}:refs/remotes/${UPSTREAM_REMOTE}/${UPSTREAM_BRANCH}"
upstream_sha="$(git -C "$tools_root" rev-parse "refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"

# ---- Fork branch must exist locally; it is the base of every sync ----

if ! git -C "$tools_root" show-ref --verify --quiet "refs/heads/$FORK_BRANCH"; then
    sync_log_error "Local branch '$FORK_BRANCH' not found."
    exit 1
fi

sync_branch="sync/${FORK_BRANCH}-${upstream_sha[1,10]}"
worktree_path="$(sync_worktree_path_for_branch "$tools_root" "$sync_branch")"

# Only one sync at a time: a sync for a different upstream commit must be finished or aborted first.
for wt in "$(sync_worktree_root "$tools_root")"/*(N/); do
    if [[ "$wt" != "$worktree_path" ]]; then
        sync_log_error "Another sync is in progress: $wt"
        sync_log "Finish it, or discard it with: just sync-abort"
        exit 1
    fi
done

link_node_modules() {
    # Share the primary checkout's installed dependencies; `just install` there updates both.
    if [[ -d "$tools_root/node_modules" && ! -e "$1/node_modules" ]]; then
        ln -s "$tools_root/node_modules" "$1/node_modules"
        # A `node_modules/` ignore rule only matches directories, not this symlink; without
        # this, `git add -A` in the worktree would commit it into the sync branch.
        local exclude
        exclude="$(git -C "$1" rev-parse --path-format=absolute --git-path info/exclude)"
        mkdir -p "${exclude:h}"
        grep -qxF '/node_modules' "$exclude" 2>/dev/null || printf '/node_modules\n' >> "$exclude"
    fi
}

warn_kept_branches() {
    # Older sync/* branches without a worktree are kept for review; list them, never delete.
    local b
    local -a kept=()
    for b in ${(f)"$(git -C "$tools_root" for-each-ref --format='%(refname:short)' refs/heads/sync/)"}; do
        [[ -z "$b" || "$b" == "$sync_branch" ]] && continue
        [[ -d "$(sync_worktree_path_for_branch "$tools_root" "$b")" ]] && continue
        kept+=("$b")
    done
    if (( ${#kept} )); then
        sync_log ""
        sync_log "⚠️  Other sync branches kept for review: ${(j:, :)kept}"
        sync_log "   Delete them with: just sync-abort orphans"
    fi
}

print_publish_hints() {
    sync_log ""
    sync_log "Review:   git log --oneline $FORK_BRANCH..$sync_branch"
    sync_log "Adopt and publish (not run automatically):"
    sync_log "  git switch $FORK_BRANCH && git merge --ff-only $sync_branch"
    if [[ "$SYNC_STRATEGY" == "rebase" ]]; then
        sync_log "  git push --force-with-lease $FORK_REMOTE $FORK_BRANCH   # rebase rewrote the fork commits"
    else
        sync_log "  git push $FORK_REMOTE $FORK_BRANCH"
    fi
    sync_log "Discard:  just sync-abort"
}

# Continue a paused merge or rebase once every conflict is staged. Stops (returns) at the next
# conflict, at leftover conflict markers, or if git refuses to continue.
continue_resolved_integration() {
    local wt="$1" rc
    while sync_is_integration_in_progress "$wt"; do
        if [[ -n "$(git -C "$wt" diff --name-only --diff-filter=U)" ]]; then
            return 0
        fi
        if git -C "$wt" diff --cached | grep -qE '^\+(<{7}|>{7})( |$)'; then
            sync_log_error "Staged changes still contain conflict markers (<<<<<<< / >>>>>>>). Fix them, git add, re-run."
            return 0
        fi
        rc=0
        if sync_is_merge_in_progress "$wt"; then
            sync_log "🔍 Conflicts resolved; completing the merge..."
            GIT_EDITOR=true git -C "$wt" -c rerere.enabled=true merge --continue >/dev/null || rc=$?
            (( rc != 0 )) && sync_log_error "git merge --continue failed in $wt."
        else
            sync_log "🔍 Conflicts resolved; continuing the rebase..."
            GIT_EDITOR=true git -C "$wt" -c rerere.enabled=true rebase --continue >/dev/null || rc=$?
            (( rc != 0 )) && sync_log_error "git rebase --continue failed in $wt (try: git rebase --skip if the commit became empty)."
        fi
        (( rc != 0 )) && return 0
    done
}

# The worktree borrows the primary's node_modules via symlink. If the integrated lockfile differs
# (or there is nothing to borrow), install real dependencies in the worktree so verify is truthful.
ensure_dependencies() {
    local wt="$1" reason=""
    [[ -z "$SYNC_LOCKFILE" || -z "$SYNC_INSTALL" ]] && return 0
    [[ -e "$wt/$SYNC_LOCKFILE" || -e "$tools_root/$SYNC_LOCKFILE" ]] || return 0
    if [[ -L "$wt/node_modules" ]]; then
        cmp -s "$tools_root/$SYNC_LOCKFILE" "$wt/$SYNC_LOCKFILE" || reason="$SYNC_LOCKFILE differs from the primary checkout"
    elif [[ ! -e "$wt/node_modules" ]]; then
        reason="no node_modules available to share"
    fi
    [[ -z "$reason" ]] && return 0
    sync_log "🔍 $reason; running '$SYNC_INSTALL' in the worktree (needs registry access)..."
    [[ -L "$wt/node_modules" ]] && rm "$wt/node_modules"
    if ! (cd "$wt" && "$tools_root/scripts/with-node.sh" ${=SYNC_INSTALL}); then
        sync_log_error "'$SYNC_INSTALL' failed in $wt. $sync_branch is kept for inspection."
        sync_log "Discard instead: just sync-abort"
        exit 1
    fi
}

# ---- Create or resume the worktree ----

if [[ -d "$worktree_path" ]]; then
    sync_log "🔍 Resuming $sync_branch at $worktree_path"
elif git -C "$tools_root" show-ref --verify --quiet "refs/heads/$sync_branch"; then
    verified_sha="$(git -C "$tools_root" config --get "branch.$sync_branch.syncverified" || true)"
    if [[ -n "$verified_sha" && "$verified_sha" == "$(git -C "$tools_root" rev-parse "refs/heads/$sync_branch")" ]]; then
        sync_log "✅ $sync_branch is already verified (${verified_sha[1,10]}). Nothing to do."
        print_publish_hints
        warn_kept_branches
        exit 0
    fi
    sync_log "🔍 Re-attaching worktree for existing $sync_branch"
    mkdir -p "$(sync_worktree_root "$tools_root")"
    git -C "$tools_root" worktree add "$worktree_path" "$sync_branch"
    link_node_modules "$worktree_path"
else
    if git -C "$tools_root" merge-base --is-ancestor "$upstream_sha" "refs/heads/$FORK_BRANCH"; then
        sync_log "✅ $FORK_BRANCH already contains $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]}). Nothing to sync."
        exit 0
    fi

    base="$(git -C "$tools_root" merge-base "refs/heads/$FORK_BRANCH" "$upstream_sha")"
    n_up="$(git -C "$tools_root" rev-list --count "$base..$upstream_sha")"
    n_fork="$(git -C "$tools_root" rev-list --count "$base..refs/heads/$FORK_BRANCH")"
    if [[ "$SYNC_STRATEGY" == "rebase" ]]; then
        sync_log "🔍 $UPSTREAM_REMOTE/$UPSTREAM_BRANCH is $n_up commit(s) ahead; $n_fork fork commit(s) on $FORK_BRANCH to replay (rebase)."
    else
        sync_log "🔍 $UPSTREAM_REMOTE/$UPSTREAM_BRANCH is $n_up commit(s) ahead to merge; $n_fork fork commit(s) on $FORK_BRANCH are kept as-is."
    fi
    git -C "$tools_root" log --oneline --no-decorate -n 20 "$base..$upstream_sha" | sed 's/^/    /'
    (( n_up > 20 )) && sync_log "    ... and $(( n_up - 20 )) more"

    mkdir -p "$(sync_worktree_root "$tools_root")"
    sync_log "🔍 Creating $sync_branch from $FORK_BRANCH at $worktree_path"
    git -C "$tools_root" worktree add -b "$sync_branch" "$worktree_path" "$FORK_BRANCH"
    link_node_modules "$worktree_path"

    set +e
    if [[ "$SYNC_STRATEGY" == "rebase" ]]; then
        # Replay only the fork's own commits (base..FORK_BRANCH) onto the upstream tip.
        sync_log "🔍 Rebasing $FORK_BRANCH onto $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]})..."
        git -C "$worktree_path" -c rerere.enabled=true rebase --onto "$upstream_sha" "$base"
    else
        sync_log "🔍 Merging $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]}) into $sync_branch..."
        git -C "$worktree_path" -c rerere.enabled=true merge \
            -m "chore(sync): merge $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]})" "$upstream_sha"
    fi
    integrate_rc=$?
    set -e
    if (( integrate_rc != 0 )) && ! sync_is_integration_in_progress "$worktree_path"; then
        sync_log_error "$SYNC_STRATEGY failed without a conflict state. Inspect: cd $worktree_path && git status"
        sync_log "Discard with: just sync-abort"
        exit 1
    fi
fi

continue_resolved_integration "$worktree_path"

if sync_is_integration_in_progress "$worktree_path"; then
    sync_log_error "$SYNC_STRATEGY paused with conflicts in $worktree_path."
    sync_log "Resolve them and stage the files in that worktree: git add -A"
    sync_log "Then re-run: just sync   (continues the $SYNC_STRATEGY and runs verify)"
    sync_log "Discard instead: just sync-abort"
    exit 1
fi

# A worktree that does not contain the upstream commit was not fully integrated
# (e.g. `git merge --abort` / `git rebase --abort` ran, or the branch was re-attached after a removal). Never verify that.
if ! git -C "$worktree_path" merge-base --is-ancestor "$upstream_sha" HEAD; then
    sync_log_error "$sync_branch does not contain ${upstream_sha[1,10]} — the $SYNC_STRATEGY is incomplete."
    sync_log "Discard it with: just sync-abort, then re-run: just sync"
    exit 1
fi

# ---- Verify the integrated tree with this checkout's justfile ----

ensure_dependencies "$worktree_path"

sync_log "🔍 Running just $SYNC_VERIFY in $worktree_path..."
set +e
JUST_JUSTFILE="$tools_root/justfile" JUST_WORKING_DIRECTORY="$worktree_path" \
    just --justfile "$tools_root/justfile" --working-directory "$worktree_path" ${=SYNC_VERIFY}
verify_rc=$?
set -e

if (( verify_rc != 0 )); then
    sync_log_error "just $SYNC_VERIFY failed in $worktree_path. $sync_branch is kept for inspection."
    sync_log "Fix in that worktree, commit, then re-run: just sync"
    sync_log "Discard instead: just sync-abort"
    exit 1
fi

# ---- Success: drop the worktree, keep the branch for review ----

head_sha="$(git -C "$worktree_path" rev-parse HEAD)"
git -C "$tools_root" worktree remove --force "$worktree_path"
# Record what was verified so a re-run for the same upstream commit is a no-op.
git -C "$tools_root" config "branch.$sync_branch.syncverified" "$head_sha"

sync_log ""
sync_log "✅ Verified sync branch: $sync_branch (${head_sha[1,10]})"
sync_log "$FORK_BRANCH, your current branch, and the upstream remote are unchanged."
print_publish_hints
warn_kept_branches
