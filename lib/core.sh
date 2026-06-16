#!/usr/bin/env bash
# Core constants, globals, and low-level helpers.
# This file is sourced by the gh-stack entry point; it is never executed directly.

STACK_MARKER="<!-- gh-stack -->"
STACK_HEADING="## Stacked PRs"
GH_STACK_TRAILER="Gh-Stack-Id"
REBASE_STATE_FILE=".git/gh-stack-rebase"

GH_USER_CACHE="${GH_USER_CACHE:-}"
FINISH_REBASE_RESULT=""

# PR metadata cache, populated once per invocation by load_pr_cache and keyed by
# head branch name. The rebase core never calls gh directly; it reads this cache
# (empty when not loaded or offline, in which case nothing is treated as merged).
declare -A PR_STATE_CACHE=()
declare -A PR_NUM_CACHE=()
declare -A PR_URL_CACHE=()
PR_CACHE_LOADED=false

usage() {
  cat <<'EOF'
gh stack — create and submit stacked pull requests

Usage:
  gh stack                    Create a stack entry (base/head branch pair) at HEAD
  gh stack submit             Push branches, create PRs, rename branches to PR numbers
  gh stack rebase [flags]     Rebase the stack onto updated parents
  gh stack sync [flags]       Fetch, rebase, push, and report PR state
  gh stack view [--json]      Show stack status
  gh stack doctor [--fix]       Verify stack integrity (optionally repair)
  gh stack unstack [--local]  Remove stack branches (commits and trailers kept)
  gh stack -h, --help         Show this help

Rebase flags:
  --upstack       Rebase from current entry to top
  --downstack     Rebase from bottom to current entry
  --continue      Continue after resolving conflicts
  --abort         Abort rebase and restore branches
  --remote <name> Remote to fetch from (rebase/sync)

Sync flags:
  --remote <name> Remote to fetch/push
  --prune         Delete local branches for merged PRs

Each stack entry head commit carries a Gh-Stack-Id trailer (UUID) for recovery.
EOF
}

die() {
  echo "✗ $*" >&2
  exit 1
}

info() {
  echo "✓ $*" >&2
}

warn() {
  echo "⚠ $*" >&2
}

require_git_repo() {
  git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
  git rev-parse HEAD >/dev/null 2>&1 || die "repository has no commits yet"
}

gh_user() {
  if [ -z "$GH_USER_CACHE" ]; then
    GH_USER_CACHE="$(gh api user --jq .login)"
  fi
  echo "$GH_USER_CACHE"
}

trunk_branch() {
  local trunk
  trunk="$(gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null || true)"
  if [ -z "$trunk" ] || [ "$trunk" = "null" ]; then
    trunk="main"
  fi
  echo "$trunk"
}

trunk_ref() {
  local trunk
  trunk="$(trunk_branch)"
  if git rev-parse --verify "origin/${trunk}" >/dev/null 2>&1; then
    echo "origin/${trunk}"
  elif git rev-parse --verify "${trunk}" >/dev/null 2>&1; then
    echo "${trunk}"
  else
    echo "origin/${trunk}"
  fi
}

trunk_sha() {
  local ref
  ref="$(trunk_ref)"
  if git rev-parse --verify "$ref" >/dev/null 2>&1; then
    git rev-parse "$ref"
  else
    local trunk
    trunk="$(trunk_branch)"
    git rev-parse "$trunk" 2>/dev/null || die "cannot resolve trunk ref"
  fi
}

remote_name() {
  local remote
  remote="$(git config --get remote.pushDefault 2>/dev/null || true)"
  if [ -n "$remote" ]; then
    echo "$remote"
    return
  fi
  echo "origin"
}

current_branch() {
  git branch --show-current 2>/dev/null || true
}

stack_prefix() {
  echo "gh/$(gh_user)"
}

gen_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    tr '[:upper:]' '[:lower:]' < /proc/sys/kernel/random/uuid
  fi
}

url_encode_branch() {
  echo "$1" | sed 's|/|%2F|g'
}

require_clean_worktree() {
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "working tree has uncommitted changes; commit or stash before running this command"
  fi
}

repo_slug() {
  gh repo view --json nameWithOwner --jq .nameWithOwner
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  printf '%s' "$s"
}
