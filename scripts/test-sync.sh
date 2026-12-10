#!/usr/bin/env zsh
# Regression suite for the `just sync` scripts (sync-via-worktree.sh, sync-lib.sh, sync-abort.sh).
# Builds throwaway git repos (a fake upstream, a fork clone, and a stub justfile), runs the real
# scripts against them, and prints PASS/FAIL per scenario. Exit 1 if any scenario fails.
# Needs git and `just` on PATH; never touches the real repository (it only reads the scripts).
set -uo pipefail
zmodload zsh/datetime

if ! whence -p just >/dev/null 2>&1; then
    print -u2 "test-sync.sh: 'just' is not installed or not on PATH (the script under test calls it)."
    exit 2
fi

SRC="$(cd "$(dirname "${(%):-%x}")" && pwd)"
T="$(mktemp -d)"
t0="$EPOCHREALTIME"

# Deterministic git: no user config, fixed identity, no hooks or signing from the environment.
export GIT_AUTHOR_NAME="sync-test" GIT_AUTHOR_EMAIL="sync-test@example.invalid"
export GIT_COMMITTER_NAME="sync-test" GIT_COMMITTER_EMAIL="sync-test@example.invalid"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# Globals shared between scenario bodies and assertion helpers.
typeset -g out="" rc=0 U_SHA="" SB="" WTP="" FORKD=""
typeset -g SCN="" RUNSEQ=0
typeset -ga SCN_FAILS=()

# ---- Assertions (record a one-line reason; never abort the harness) ----

fail() { SCN_FAILS+=("$*"); }
assert_rc() { [[ "$rc" == "$1" ]] || fail "rc=$rc, expected $1"; }
assert_contains() { [[ "$out" == *"$1"* ]] || fail "output lacks: $1"; }
assert_not_contains() { [[ "$out" != *"$1"* ]] || fail "output unexpectedly has: $1"; }
assert_eq() { [[ "$2" == "$3" ]] || fail "$1: got '$2', expected '$3'"; }
assert_true() { local desc="$1"; shift; "$@" >/dev/null 2>&1 || fail "$desc"; }
assert_false() { local desc="$1"; shift; "$@" >/dev/null 2>&1 && fail "$desc"; return 0; }

# ---- Predicates and small queries ----

has_branch() { git -C "$1" show-ref --verify --quiet "refs/heads/$2"; }
has_remote() {
    local r
    for r in ${(f)"$(git -C "$1" remote)"}; do [[ "$r" == "$2" ]] && return 0; done
    return 1
}
is_ancestor() { git -C "$1" merge-base --is-ancestor "$2" "$3"; }
nparents() {
    local s="$(git -C "$1" rev-list --parents -n 1 "$2")"
    local -a w=( ${=s} )
    print -r -- $(( $#w - 1 ))
}
subject_starts() { [[ "$(git -C "$1" log -1 --format=%s "$2")" == "$3"* ]]; }
# Every commit reachable from fork main must be an ancestor of the sync branch.
fork_commits_kept() {
    local r
    for r in ${(f)"$(git -C "$1" rev-list main)"}; do
        git -C "$1" merge-base --is-ancestor "$r" "$2" || return 1
    done
    return 0
}
no_conflict_markers() { ! grep -qE '^(<{7}|>{7})( |$)' "$1"; }

# ---- Fixtures and drivers ----

# Sets U_SHA (upstream tip), SB (sync branch name), FORKD, WTP (worktree path) for fixture $1.
setvars() {
    U_SHA="$(git -C "$T/$1/up.git" rev-parse main)"
    SB="sync/main-${U_SHA[1,10]}"
    FORKD="$T/$1/fork"
    WTP="$FORKD/.sync-worktrees/sync-main-${U_SHA[1,10]}"
}

# new_fixture <name> [conflict]
# up.git = fake upstream (a.txt "line1", lock.txt). fork = clone of up.git with origin -> origin.git,
# plus fork commits f1/f2, optionally a commit editing a.txt line1, then the sync scripts and a stub justfile.
new_fixture() {
    local name="$1" mode="${2:-}" d="$T/$1"
    mkdir -p "$d"
    git init -q --bare -b main "$d/up.git"
    git clone -q "$d/up.git" "$d/upw" 2>/dev/null
    printf 'line1\n' >| "$d/upw/a.txt"
    printf 'lock\n' >| "$d/upw/lock.txt"
    git -C "$d/upw" add -A
    git -C "$d/upw" commit -q -m "upstream: init"
    git -C "$d/upw" push -q origin main

    git init -q --bare -b main "$d/origin.git"
    git clone -q "$d/up.git" "$d/fork" 2>/dev/null
    git -C "$d/fork" remote set-url origin "$d/origin.git"

    printf 'f1\n' >| "$d/fork/f1.txt"
    git -C "$d/fork" add -A
    git -C "$d/fork" commit -q -m "fork: f1"
    printf 'f2\n' >| "$d/fork/f2.txt"
    git -C "$d/fork" add -A
    git -C "$d/fork" commit -q -m "fork: f2"
    if [[ "$mode" == conflict ]]; then
        printf 'fork-line1\n' >| "$d/fork/a.txt"
        git -C "$d/fork" add -A
        git -C "$d/fork" commit -q -m "fork: edit a.txt line1"
    fi

    mkdir -p "$d/fork/scripts"
    local f
    for f in sync-lib.sh sync-via-worktree.sh sync-abort.sh; do
        cp -p "$SRC/$f" "$d/fork/scripts/$f"
    done
    printf '#!/usr/bin/env zsh\nexec "$@"\n' >| "$d/fork/scripts/with-node.sh"
    chmod +x "$d/fork/scripts/with-node.sh"
    cat >| "$d/fork/justfile" <<'EOF'
set shell := ["zsh", "-uc"]

verify:
    echo VERIFY-OK

bad:
    exit 1
EOF
    printf '.sync-worktrees/\n' >| "$d/fork/.gitignore"
    git -C "$d/fork" add -A
    git -C "$d/fork" commit -q -m "fork: sync scripts"
    git -C "$d/fork" push -q origin main
}

# up_commit <fixture> <file> <content> [msg]: commit and push one upstream change.
up_commit() {
    local fx="$1" file="$2" content="$3" msg="${4:-upstream: edit $2}"
    printf '%s\n' "$content" >| "$T/$fx/upw/$file"
    git -C "$T/$fx/upw" add -A
    git -C "$T/$fx/upw" commit -q -m "$msg"
    git -C "$T/$fx/upw" push -q origin main
}

# run_sync <fixture> [ENV=VAL ...]: runs sync-via-worktree.sh in the fork; sets $out and $rc.
run_sync() {
    local fx="$1"; shift
    local d="$T/$fx"
    out="$( cd "$d/fork" && env FORK_REMOTE=origin FORK_BRANCH=main UPSTREAM_REMOTE=upstream \
        UPSTREAM_BRANCH=main UPSTREAM_URL="$d/up.git" SYNC_INSTALL= SYNC_LOCKFILE= SYNC_VERIFY=verify \
        "$@" zsh scripts/sync-via-worktree.sh 2>&1 )"
    rc=$?
    RUNSEQ=$(( RUNSEQ + 1 ))
    print -r -- "$out" >| "$T/run-$RUNSEQ-$SCN.log"
}

# run_abort <fixture> [arg]: runs sync-abort.sh in the fork; sets $out and $rc.
run_abort() {
    local fx="$1"; shift
    out="$( cd "$T/$fx/fork" && zsh scripts/sync-abort.sh "$@" 2>&1 )"
    rc=$?
    RUNSEQ=$(( RUNSEQ + 1 ))
    print -r -- "$out" >| "$T/run-$RUNSEQ-$SCN.log"
}

# ---- Scenarios (function names are the scenario names) ----

merge_default_no_conflict() {
    new_fixture s01
    up_commit s01 u1.txt up1
    setvars s01
    local before="$(git -C "$FORKD" rev-parse main)"
    run_sync s01
    assert_rc 0
    assert_contains "to merge"
    assert_contains "kept as-is"
    assert_true "branch $SB not created" has_branch "$FORKD" "$SB"
    assert_eq "tip parent count" "$(nparents "$FORKD" "$SB")" 2
    assert_true "merge subject does not start with 'chore(sync): merge upstream/main'" \
        subject_starts "$FORKD" "$SB" "chore(sync): merge upstream/main"
    assert_true "a fork commit is not an ancestor of $SB" fork_commits_kept "$FORKD" "$SB"
    assert_true "upstream tip is not an ancestor of $SB" is_ancestor "$FORKD" "$U_SHA" "$SB"
    assert_eq "main moved" "$(git -C "$FORKD" rev-parse main)" "$before"
    assert_false "worktree still exists" test -d "$WTP"
    assert_eq "syncverified config" \
        "$(git -C "$FORKD" config --get "branch.$SB.syncverified")" "$(git -C "$FORKD" rev-parse "$SB")"
    assert_false "upstream remote still present" has_remote "$FORKD" upstream
    assert_contains "git merge --ff-only"
    assert_contains "git push origin main"
    assert_not_contains "--force-with-lease"
    assert_not_contains "gh pr create"
    assert_not_contains "git push -u"
}

rerun_is_noop() {
    new_fixture s02
    up_commit s02 u1.txt up1
    setvars s02
    run_sync s02
    assert_rc 0
    run_sync s02
    assert_rc 0
    assert_contains "already verified"
}

merge_conflict_resume() {
    new_fixture s03 conflict
    up_commit s03 a.txt upstream-line1
    setvars s03
    run_sync s03
    assert_rc 1
    assert_contains "merge paused with conflicts"
    assert_true "MERGE_HEAD missing after conflict" git -C "$WTP" rev-parse -q --verify MERGE_HEAD

    run_sync s03
    assert_rc 1
    assert_contains "merge paused with conflicts"

    printf 'resolved\n' >| "$WTP/a.txt"
    git -C "$WTP" add -A
    run_sync s03
    assert_rc 0
    assert_contains "completing the merge"
    assert_contains "VERIFY-OK"
    assert_eq "tip parent count" "$(nparents "$FORKD" "$SB")" 2
}

merge_marker_guard() {
    new_fixture s04 conflict
    up_commit s04 a.txt upstream-line1
    setvars s04
    run_sync s04
    assert_rc 1
    git -C "$WTP" add -A
    local head_before="$(git -C "$WTP" rev-parse HEAD)"
    run_sync s04
    assert_rc 1
    assert_contains "conflict markers"
    assert_true "MERGE_HEAD gone after marker guard" git -C "$WTP" rev-parse -q --verify MERGE_HEAD
    assert_eq "HEAD moved (merge commit created?)" "$(git -C "$WTP" rev-parse HEAD)" "$head_before"
}

failing_gate_then_resume() {
    new_fixture s05
    up_commit s05 u1.txt up1
    setvars s05
    run_sync s05 SYNC_VERIFY=bad
    assert_rc 1
    assert_true "branch missing after failed gate" has_branch "$FORKD" "$SB"
    assert_true "worktree missing after failed gate" test -d "$WTP"
    run_sync s05 SYNC_VERIFY=verify
    assert_rc 0
}

abort_variants() {
    # (a) paused merge is discarded with its branch; (c) a second plain abort has nothing to do; (d) bogus arg.
    new_fixture s06a conflict
    up_commit s06a a.txt upstream-line1
    setvars s06a
    run_sync s06a
    assert_rc 1
    run_abort s06a
    assert_rc 0
    assert_false "worktree survived abort" test -d "$WTP"
    assert_false "sync branch survived abort" has_branch "$FORKD" "$SB"
    run_abort s06a
    assert_rc 0
    assert_contains "No sync in progress"
    run_abort s06a bogus
    assert_rc 1

    # (b) a verified kept branch survives plain abort; `orphans` deletes it.
    new_fixture s06b
    up_commit s06b u1.txt up1
    setvars s06b
    run_sync s06b
    assert_rc 0
    run_abort s06b
    assert_true "kept branch deleted by plain abort" has_branch "$FORKD" "$SB"
    run_abort s06b orphans
    assert_contains "Deleted orphaned branch"
    assert_false "kept branch survived orphans abort" has_branch "$FORKD" "$SB"
}

invalid_strategy() {
    new_fixture s07
    run_sync s07 SYNC_STRATEGY=bogus
    assert_rc 1
    assert_contains "Unknown SYNC_STRATEGY"
    assert_false "upstream remote was added" has_remote "$T/s07/fork" upstream
}

already_contains_upstream() {
    new_fixture s08
    setvars s08
    run_sync s08
    assert_rc 0
    assert_contains "Nothing to sync"
    assert_false "upstream remote still present" has_remote "$T/s08/fork" upstream
}

rerere_reuse() {
    # Conflict resolved to completion (rerere records the resolution), then the sync branch is
    # discarded with `orphans` (a plain abort keeps verified branches), and the same sync is re-run.
    new_fixture s09 conflict
    up_commit s09 a.txt upstream-line1
    setvars s09
    run_sync s09
    assert_rc 1
    printf 'resolved\n' >| "$WTP/a.txt"
    git -C "$WTP" add -A
    run_sync s09
    assert_rc 0
    run_abort s09 orphans
    assert_false "sync branch survived orphans abort" has_branch "$FORKD" "$SB"
    run_sync s09
    if [[ "$out" == *"Resolved 'a.txt' using previous resolution"* ]]; then
        : # rerere reused the recorded resolution
    elif [[ -f "$WTP/a.txt" ]] && no_conflict_markers "$WTP/a.txt"; then
        : # a.txt already clean in the worktree
    else
        fail "no rerere reuse: no 'previous resolution' message and a.txt still has markers (rc=$rc)"
    fi
}

rebase_default_off_and_rebase_mode() {
    new_fixture s10
    up_commit s10 u1.txt up1
    setvars s10
    local before="$(git -C "$FORKD" rev-parse main)"
    run_sync s10 SYNC_STRATEGY=rebase
    assert_rc 0
    assert_contains "to replay (rebase)"
    assert_eq "tip parent count" "$(nparents "$FORKD" "$SB")" 1
    assert_true "upstream tip is not an ancestor of $SB" is_ancestor "$FORKD" "$U_SHA" "$SB"
    assert_eq "main moved" "$(git -C "$FORKD" rev-parse main)" "$before"
    assert_contains "git push --force-with-lease origin main"
    assert_contains "git merge --ff-only"
    assert_not_contains "gh pr create"
}

rebase_conflict_resume_and_marker_guard() {
    new_fixture s11 conflict
    up_commit s11 a.txt upstream-line1
    setvars s11
    run_sync s11 SYNC_STRATEGY=rebase
    assert_rc 1
    assert_contains "rebase paused with conflicts"
    git -C "$WTP" add -A
    run_sync s11 SYNC_STRATEGY=rebase
    assert_rc 1
    assert_contains "conflict markers"
    printf 'resolved\n' >| "$WTP/a.txt"
    git -C "$WTP" add -A
    run_sync s11 SYNC_STRATEGY=rebase
    assert_rc 0
    assert_contains "continuing the rebase"
}

incomplete_guard_rebase() {
    new_fixture s12 conflict
    up_commit s12 a.txt upstream-line1
    setvars s12
    run_sync s12 SYNC_STRATEGY=rebase
    assert_rc 1
    git -C "$WTP" rebase --abort >/dev/null 2>&1
    run_sync s12 SYNC_STRATEGY=rebase
    assert_rc 1
    assert_contains "is incomplete"
    assert_not_contains "VERIFY-OK"
}

incomplete_guard_merge() {
    new_fixture s13 conflict
    up_commit s13 a.txt upstream-line1
    setvars s13
    run_sync s13
    assert_rc 1
    git -C "$WTP" merge --abort >/dev/null 2>&1
    run_sync s13
    assert_rc 1
    assert_contains "merge is incomplete"
    assert_not_contains "VERIFY-OK"
}

other_sync_in_progress_blocks() {
    new_fixture s14 conflict
    up_commit s14 a.txt upstream-line1
    setvars s14
    run_sync s14
    assert_rc 1
    up_commit s14 u2.txt up2
    run_sync s14
    assert_rc 1
    assert_contains "Another sync is in progress"
}

kept_branch_warning() {
    new_fixture s15
    up_commit s15 u1.txt up1
    run_sync s15
    assert_rc 0
    up_commit s15 u2.txt up2
    run_sync s15
    assert_rc 0
    assert_contains "Other sync branches kept for review"
}

# ---- Runner ----

typeset -ga SCENARIOS=(
    merge_default_no_conflict
    rerun_is_noop
    merge_conflict_resume
    merge_marker_guard
    failing_gate_then_resume
    abort_variants
    invalid_strategy
    already_contains_upstream
    rerere_reuse
    rebase_default_off_and_rebase_mode
    rebase_conflict_resume_and_marker_guard
    incomplete_guard_rebase
    incomplete_guard_merge
    other_sync_in_progress_blocks
    kept_branch_warning
)

typeset -ga ROWS=()
typeset -i n_pass=0 n_fail=0 num=0

for name in "${SCENARIOS[@]}"; do
    num=$(( num + 1 ))
    SCN="$name"
    SCN_FAILS=()
    out=""
    rc=0
    "$name"
    if (( $#SCN_FAILS )); then
        n_fail=$(( n_fail + 1 ))
        ROWS+=("$num|$name|FAIL|${(j:; :)SCN_FAILS}")
    else
        n_pass=$(( n_pass + 1 ))
        ROWS+=("$num|$name|PASS|")
    fi
done

print ""
printf '%-3s %-38s %-6s %s\n' "#" "scenario" "result" "reason"
printf '%-3s %-38s %-6s %s\n' "---" "--------------------------------------" "------" "------"
for row in "${ROWS[@]}"; do
    IFS='|' read -r r_num r_name r_res r_why <<< "$row"
    printf '%-3s %-38s %-6s %s\n' "$r_num" "$r_name" "$r_res" "$r_why"
done
print ""
printf 'Totals: %d passed, %d failed, %d total\n' "$n_pass" "$n_fail" "${#SCENARIOS[@]}"
printf 'Runtime: %.1fs\n' "$(( EPOCHREALTIME - t0 ))"
if (( n_fail > 0 )); then
    print "Scratch left at $T for inspection (run-N-<scenario>.log holds each run's output)."
    exit 1
fi
print "All scenarios passed; scratch left at $T (safe to delete)."
exit 0
