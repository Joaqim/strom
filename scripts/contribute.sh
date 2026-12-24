#!/usr/bin/env bash
# Local-only maintenance helper for this machine's radicle contribution flow.
# It lives on develop (the consumption branch) and must never be cherry-picked
# into a rad patch or stage branch: upstream does not use it.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RAD_HOME=${RAD_HOME:-$REPO_ROOT/.radicle}
export RAD_HOME

# rad 1.9.1 has no `rad patch list --json`, so open patches map to their
# branches in this table. Keep it current when a patch is opened, merged,
# or archived. Format: "<patch-id> <branch>".
PATCH_BRANCHES=(
    "435defb feat-gamescope-size-env"
    "99a8f6c docs-lsteamclient-emu-rule"
    "f5e13f7 feat/mirror-gateway-port"
    "3f2c2fa feat/state-dir"
    "8bf6056 docs-upstream-findings"
    "120e63d fix/mk-game-vulkan-icd"
    "e203536 no-gamescope-launch"
    "a068478 overlay-expose"
    "735c360 system-deprecation"
    "7b9de19 sidecar-runtime-dir-discovery"
    "501bb2d mirror-gateway-env"
    "87901f4 mirror-gateway-listen"
    "1c4791e hm-per-user-module"
    "4623866 docs-workflow-amendments"
    "a60c5cb docs-distribution"
    "f48ef7f fix-proton-gnutls"
    "f89089f patch-loop-hero"
    "cfb8a30 patch-gloomwood"
    "98ee1f9 patch-darkwood"
    "224cacd patch-queens-domain"
    "492ab9c patch-find-the-needle"
    "b616def patch-tom-the-postgirl"
    "1c3dc3a patch-casualties-unknown"
    "5eec5c7 patch-pin-ipfs-app"
    "8b027ef patch-gateway-port-default"
    "e9ce3ee patch-bwrap-container-parent"
    "a4f35d8 patch-zombies-arent-real"
    "ccd299a patch-probably-stolen"
    "58fc975 patch-infamous-second-son"
    "4b23655 patch-south-of-midnight"
    "f3e22a2 env-flag"
    "6b380d3 xorg-renames"
    "713bb2f patch-can-em-all"
    "dcf184b patch-tape-to-tape"
    "94970c0 patch-bodycam"
    "c5b8f1e patch-bodycam-steambridge"
    "a25a34a patch-bodycam-onlinefix"
    "8964117 patch-potato-please"
    "d61852e patch-thank-goodness-youre-here"
    "2dae682 patch-abyssal-lapidary"
    "eb32ebb patch-data-archive"
    "1a80db9 patch-registry-locations"
)

# `rad patch update` without --base re-derives the base from the default
# branch, silently unstacking a stacked patch. Patches listed here get their
# base re-applied on every sync. Format: "<patch-id> <parent-patch-id>".
# The base passed to rad is the parent patch's current head commit, resolved
# at sync time: rad 1.9.1 stores a patch id given to --base verbatim as the
# revision base, which is not a commit.
STACKED_BASES=(
    "501bb2d f5e13f7"
    "87901f4 501bb2d"
    "1c4791e 3f2c2fa"
    "8b027ef f5e13f7"
    "a60c5cb f5e13f7"
    "c5b8f1e 94970c0"
    "a25a34a c5b8f1e"
    "1a80db9 eb32ebb"
)

die() {
    echo "error: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage:
  contribute.sh preflight
  contribute.sh sync [--dry-run] [--force-range] <patch-id> <base>..<tip>>

preflight  Fetch rad, fast-forward local master, and report which stage/*
           branches and rad-patch branches are stale against master.
sync       Cherry-pick the commits of <base>..<tip> that the patch branch
           does not already carry (patch-id comparison) onto that branch
           inside its worktree, then force-push to rad, update the patch,
           and sync. --dry-run stops after showing the cherry-pick plan.
           Stacked patches listed in STACKED_BASES get their base
           re-applied to `rad patch update` (without --base rad unstacks).
           --force-range overrides the foreign-carries guard when the range
           knowingly sweeps commits another tracked patch already carries.
EOF
}

patch_head() {
    rad patch show "$1" | sed -n 's/.*Head *\([0-9a-f]\{40\}\).*/\1/p' | head -n1
}

# Commits of <tip> that <branch> already carries, by patch-id. git cherry
# gives every empty commit the same patch-id, so an empty stage marker would
# count as carried whenever the branch holds any empty commit; empty commits
# count as carried only when the branch has an empty commit with the same
# subject.
carried_commits() {
    local branch=$1 tip=$2 c
    local -A empty_subjects=()
    while read -r c; do
        if is_empty_commit "$c"; then
            empty_subjects[$(git log -1 --format=%s "$c")]=1
        fi
    done < <(git rev-list "master..${branch}")
    while read -r marker c; do
        [ "$marker" = "-" ] || continue
        if is_empty_commit "$c"; then
            [ -n "${empty_subjects[$(git log -1 --format=%s "$c")]:-}" ] || continue
        fi
        echo "$c"
    done < <(git cherry "$branch" "$tip")
}

is_empty_commit() {
    [ "$(git rev-parse "${1}^{tree}")" = "$(git rev-parse --verify --quiet "${1}^^{tree}")" ]
}

cmd_preflight() {
    git fetch rad
    git fetch rad master:master

    local branches=()
    mapfile -t branches < <(git for-each-ref --format='%(refname:short)' 'refs/heads/stage/')
    local entry
    for entry in "${PATCH_BRANCHES[@]}"; do
        branches+=("${entry#* }")
    done

    local b count stale=0
    for b in ${branches[@]+"${branches[@]}"}; do
        count=$(git rev-list --count "${b}..master")
        if [ "$count" -gt 0 ]; then
            stale=$((stale + 1))
            printf 'STALE  %-28s %s commit(s) on master missing from branch\n' "$b" "$count"
            git log --format='       %h %s' "${b}..master"
        else
            printf 'ok     %s\n' "$b"
        fi
    done

    local id rad_head
    for entry in "${PATCH_BRANCHES[@]}"; do
        id=${entry%% *}
        b=${entry#* }
        rad_head=$(patch_head "$id")
        if [ -n "$rad_head" ] && ! git merge-base --is-ancestor "$rad_head" "$b" 2>/dev/null; then
            printf 'WARN   %-28s rad patch %s head %s is not an ancestor of the local tip\n' \
                "$b" "$id" "${rad_head:0:7}"
        fi
    done

    echo
    echo "stale branches: $stale"
}

cmd_sync() {
    local dry_run=false force_range=false
    local args=()
    local a
    for a in "$@"; do
        case "$a" in
            --dry-run) dry_run=true ;;
            --force-range) force_range=true ;;
            -*) die "unknown option: $a" ;;
            *) args+=("$a") ;;
        esac
    done
    [ "${#args[@]}" -eq 2 ] || {
        usage >&2
        exit 2
    }
    local patch_id=${args[0]} range=${args[1]}

    local branch='' entry
    for entry in "${PATCH_BRANCHES[@]}"; do
        if [ "${entry%% *}" = "$patch_id" ]; then
            branch=${entry#* }
        fi
    done
    [ -n "$branch" ] || die "patch ${patch_id} is not in the PATCH_BRANCHES table"

    local base='' parent=''
    for entry in "${STACKED_BASES[@]}"; do
        if [ "${entry%% *}" = "$patch_id" ]; then
            parent=${entry#* }
        fi
    done
    if [ -n "$parent" ]; then
        base=$(patch_head "$parent")
        [ -n "$base" ] || die "cannot resolve the head of parent patch ${parent}"
        git cat-file -e "${base}^{commit}" 2>/dev/null ||
            die "parent patch ${parent} head ${base} is not a local commit (git fetch rad)"
    fi

    local worktree
    worktree=$(git worktree list --porcelain | awk -v b="refs/heads/${branch}" '
        /^worktree / { wt = substr($0, 10) }
        /^branch / { if ($2 == b) print wt }')
    [ -n "$worktree" ] || die "no worktree found with ${branch} checked out"

    [ -z "$(git -C "$worktree" status --short)" ] || die "${worktree} has uncommitted changes"

    local tip=$range
    case "$range" in
        *..*) tip=${range##*..} ;;
    esac
    git rev-parse --verify --quiet "${tip}^{commit}" >/dev/null ||
        die "cannot resolve range ${range}"

    local -A carried=()
    local c
    while read -r c; do
        carried[$c]=1
    done < <(carried_commits "$branch" "$tip")

    local missing=()
    while read -r c; do
        [ -n "${carried[$c]:-}" ] || missing+=("$c")
    done < <(git rev-list --reverse "$range")

    echo "patch   ${patch_id} (${branch})"
    echo "target  ${worktree}"
    if [ -n "$base" ]; then
        echo "base    ${base} (head of parent patch ${parent}, re-applied on update)"
    fi
    if [ "${#missing[@]}" -eq 0 ]; then
        echo "nothing to sync: ${branch} already carries every commit in ${range} (patch-id match)"
        exit 0
    fi

    # A missing commit whose patch-id another tracked patch branch already
    # carries does not belong to this patch. That pattern is a range like
    # master..develop sweeping other arcs' commits because rad master trails
    # develop, which would cherry-pick the whole backlog onto the branch.
    local -A missing_set=() foreign=()
    local other
    for c in "${missing[@]}"; do
        missing_set[$c]=1
    done
    for entry in "${PATCH_BRANCHES[@]}"; do
        other=${entry#* }
        [ "$other" != "$branch" ] || continue
        git rev-parse --verify --quiet "refs/heads/${other}" >/dev/null 2>&1 || continue
        while read -r c; do
            [ -n "${missing_set[$c]:-}" ] || continue
            [ -n "${foreign[$c]:-}" ] || foreign[$c]=$other
        done < <(carried_commits "$other" "$tip")
    done
    if [ "${#foreign[@]}" -gt 0 ]; then
        echo "range ${range} sweeps commits already carried by other tracked patches:" >&2
        for c in "${missing[@]}"; do
            [ -n "${foreign[$c]:-}" ] || continue
            printf '       %s %s (carried by %s)\n' \
                "${c:0:7}" "$(git log -1 --format=%s "$c")" "${foreign[$c]}" >&2
        done
        if [ "$force_range" != true ]; then
            die "narrow the range to this patch's commits, or pass --force-range"
        fi
        echo "warning: --force-range given, carrying them anyway" >&2
    fi

    echo "commits to cherry-pick:"
    git log --no-walk=unsorted --oneline "${missing[@]}"

    if [ "$dry_run" = true ]; then
        echo "dry run: stopping before cherry-pick"
        exit 0
    fi

    local old_tip
    old_tip=$(git rev-parse "${branch}")

    # Stage-marker commits are legitimately empty; without --allow-empty the
    # sequence aborts on the first one with "The previous cherry-pick is now
    # empty" and leaves the branch mid-carry.
    if ! git -C "$worktree" -c commit.gpgsign=false cherry-pick --allow-empty "${missing[@]}"; then
        die "cherry-pick failed: resolve in ${worktree} (or 'git cherry-pick --abort' there), then rerun sync with the remaining range"
    fi

    local new_tip
    new_tip=$(git rev-parse "${branch}")

    if ! (cd "$worktree" &&
        PRE_COMMIT_FROM_REF="$old_tip" PRE_COMMIT_TO_REF="$new_tip" \
            bash "$REPO_ROOT/scripts/check-no-signed-commits.sh"); then
        die "signed commits landed in ${old_tip:0:7}..${new_tip:0:7}; redo them unsigned"
    fi

    # rad's transport rejects a plain --force while push.useForceIfIncludes is
    # enabled (it is, globally, on this machine), so the check is disabled
    # per-invocation. This is the known-good force-push path for rad.
    # The pre-push pre-commit shim aborts with "No .pre-commit-config.yaml
    # file was found" when this script runs from a worktree: the config is a
    # gitignored symlink present only in the main checkout. Signed-commit
    # safety is already ensured by the manual check above, so the shim is
    # silenced rather than satisfied here.
    PRE_COMMIT_ALLOW_NO_CONFIG=1 \
        git -c push.useForceIfIncludes=false push --force rad "$branch"

    # rad 1.9.1 `patch update` derives the new head from the working copy, so
    # it must run where the patch branch is checked out. --base is mandatory
    # for stacked patches: without it rad re-derives the base from the
    # default branch and unstacks the patch.
    local update_args=("$patch_id" -m "sync from develop: ${range}")
    if [ -n "$base" ]; then
        update_args+=(--base "$base")
    fi
    (cd "$worktree" && rad patch update "${update_args[@]}")

    local sync_status=ok
    if ! rad sync; then
        sync_status='failed (often announce-accounting noise; check the node log for "fetched ... from us")'
    fi

    echo
    echo "summary"
    echo "  branch    ${branch} ${old_tip:0:7} -> ${new_tip:0:7}"
    rad patch show "$patch_id" | grep 'Revision' | tail -n1 || true
    echo "  rad sync  ${sync_status}"
}

case "${1:-}" in
    preflight) shift && cmd_preflight "$@" ;;
    sync) shift && cmd_sync "$@" ;;
    -h | --help | help) usage ;;
    *)
        usage >&2
        exit 2
        ;;
esac
