#!/usr/bin/env bash
# Fails when a branch changes more files than a pull request may contain.
#
# Usage: check-pr-size.sh [--base <ref>] [--head <ref>] [--max <n>]
#
# Two callers, one script. ci-pr passes both ends of the pull request. The
# `pr-size` lefthook job passes nothing, so the base is worked out here:
# $PR_BASE, then the branch below this one in a gh stack, then the base of the
# branch's open pull request, then the remote's default branch. Every base but a stack's parent
# is read from origin, since the local copy only moves on a pull.
#
# Either way a stacked branch is measured against the layer below it, so each
# layer is counted on its own rather than accumulating the whole stack. On a
# pull request GitHub has already set the base to the parent branch. A base read from origin is
# fetched first, since origin's copy only moves on a fetch and a stale one counts everything the
# base gained since as this branch's own; PR_NO_FETCH=1 skips that, and an offline or failed fetch
# falls back to what is there. PR_PROMOTION=true skips
# the count, for a promotion pull request (see above).
#
# PR_EXCLUDE is a space-separated list of paths (or pathspecs) left out of the count, for files
# nobody reviews line by line, such as screenshots a script retakes. Empty by default.
set -euo pipefail

# A promotion carries commits that each passed this check in their own pull request, so
# counting them together measures how long the branch has lived, not how big any change is.
# The caller says it is one (ci-pr's pr-checks action does, for a release/v* branch into the
# default branch, which promote-release.yml opens); the hook never does, since a push cannot know where its pull request will go.
if [[ "${PR_PROMOTION:-}" == true ]]; then
    echo "✔ promotion pull request; its changes were checked one by one"
    exit 0
fi

max="${PR_MAX_FILES:-20}"
base="${PR_BASE:-}"
head_ref="${PR_HEAD:-HEAD}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --base)
            base="$2"
            shift 2
            ;;
        --head)
            head_ref="$2"
            shift 2
            ;;
        --max)
            max="$2"
            shift 2
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 64
            ;;
    esac
done

stack_parent() {
    command -v gh >/dev/null 2>&1 || return 0
    command -v jq >/dev/null 2>&1 || return 0
    local branch
    branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [[ -n "${branch}" ]] || return 0
    # `gh stack view --json` lists branches bottom-to-top; a layer's base is the one below it.
    gh stack view --json 2>/dev/null | jq -r --arg b "${branch}" '
        ([.branches[].name] | index($b)) as $i
        | if $i == null then empty
        elif $i == 0 then .trunk
        else .branches[$i - 1].name end' 2>/dev/null || true
}

# A pull request that targets something other than the default branch (develop,
# a release branch) has to be measured against that, or every fix-up push to it
# counts the unreleased work the two branches differ by.
pr_base() {
    command -v gh >/dev/null 2>&1 || return 0
    gh pr view --json baseRefName --jq .baseRefName 2>/dev/null || true
}

default_branch() {
    git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true
}

resolve() {
    # Prefer the local ref (a stack's parents are local branches), fall back to origin.
    if git rev-parse --verify --quiet "$1" >/dev/null; then
        printf '%s' "$1"
    elif git rev-parse --verify --quiet "origin/$1" >/dev/null; then
        printf 'origin/%s' "$1"
    fi
}

resolve_remote_first() {
    if git rev-parse --verify --quiet "origin/$1" >/dev/null; then
        printf 'origin/%s' "$1"
    else
        resolve "$1"
    fi
}

# A base nobody named is a guess, and a wrong guess must not block a push: CI
# measures the real pull request. A base somebody named has to resolve.
guessed=false
stacked=false
if [[ -z "${base}" ]]; then
    guessed=true
    default="$(default_branch)"
    [[ -n "${default}" ]] || default="main"
    base="$(stack_parent)"
    [[ -z "${base}" ]] || stacked=true
    [[ -n "${base}" ]] || base="$(pr_base)"
    [[ -n "${base}" ]] || base="${default}"
fi

# Bring origin's copy of the base up to date. Best effort: a fetch that fails (offline, no origin,
# a local-only branch) leaves the ref as it was. A commit SHA, which ci-pr passes, needs no fetch,
# and neither does a stack's parent, which is read locally.
fetch_base() {
    local name="${base#origin/}"
    [[ -z "${PR_NO_FETCH:-}" && "${stacked}" != true ]] || return 0
    [[ ! "${name}" =~ ^[0-9a-f]{40}$ ]] || return 0
    git remote get-url origin >/dev/null 2>&1 || return 0
    GIT_TERMINAL_PROMPT=0 git fetch --quiet --no-tags origin \
        "+refs/heads/${name}:refs/remotes/origin/${name}" >/dev/null 2>&1 || true
}
fetch_base

# Nobody commits to the default branch, or to develop, locally, so the local
# copy is as old as the last pull. A branch cut from a fresher origin then counts
# every file the base gained in between as its own. origin's copy is what the
# pull request is measured against, so it wins for every base, named or
# guessed. Only a stack's parent stays local-first: it can be a branch that was
# never pushed.
if [[ "${stacked}" == true ]]; then
    base_ref="$(resolve "${base}")"
else
    base_ref="$(resolve_remote_first "${base}")"
fi
head_resolved="$(resolve "${head_ref}")"

if [[ -z "${base_ref}" || -z "${head_resolved}" ]]; then
    if [[ "${guessed}" == true ]]; then
        echo "⚠ Base '${base}' not found; skipping PR size check." >&2
        exit 0
    fi
    echo "✖ Cannot resolve ${base}...${head_ref}; fetch both refs first." >&2
    exit 1
fi

# The merge base, not the tip: files the base gained since the branch started
# are not this PR's doing.
merge_base="$(git merge-base "${base_ref}" "${head_resolved}")"

# Each PR_EXCLUDE entry becomes an `:(exclude)` pathspec. Unquoted on purpose: the list is split on
# whitespace, and noglob keeps a `*` in an entry for git to match rather than the shell.
exclude=()
set -f
for entry in ${PR_EXCLUDE:-}; do
    exclude+=(":(exclude)${entry}")
done
set +f

files="$(git diff --name-only "${merge_base}" "${head_resolved}" -- . ${exclude[@]+"${exclude[@]}"})"
if [[ -z "${files}" ]]; then
    count=0
else
    count="$(wc -l <<<"${files}" | tr -d ' ')"
fi

skipped=""
if ((${#exclude[@]} > 0)); then
    skipped="$(git diff --name-only "${merge_base}" "${head_resolved}" | grep -vxFf <(printf '%s\n' "${files}") || true)"
fi
skipped_count=0
[[ -z "${skipped}" ]] || skipped_count="$(wc -l <<<"${skipped}" | tr -d ' ')"
note=""
((skipped_count == 0)) || note=" (${skipped_count} excluded by PR_EXCLUDE)"

if ((count <= max)); then
    echo "✔ ${count}/${max} files changed vs ${base_ref}${note}"
    exit 0
fi

cat >&2 <<MSG
✖ This branch changes ${count} files vs ${base_ref} (max ${max})${note}.

    Split it into a stack of smaller PRs:
    gh extension install github/gh-stack   # once
    gh stack init <first-branch>           # or adopt existing branches
    gh stack add <next-branch>             # commit a slice, repeat
    gh stack submit                        # push and open linked PRs

    Each layer is measured against the one below it, so a stack of small PRs
    passes where one large PR does not.

    Docs: https://docs.github.com/en/pull-requests/get-started/about-stacked-prs
MSG
printf '\nFiles changed:\n' >&2
printf '%s\n' "${files}" >&2
if [[ -n "${skipped}" ]]; then
    printf '\nNot counted (PR_EXCLUDE):\n' >&2
    printf '%s\n' "${skipped}" >&2
fi
exit 1
