#!/usr/bin/env bash
# Stack model: trailer/id helpers, entry discovery, and the PR metadata cache.
# This file is sourced by the gh-stack entry point; it is never executed directly.

commit_stack_id() {
  local commitish="$1"
  local id
  id="$(git show -s --format="%(trailers:key=${GH_STACK_TRAILER},valueonly)" "$commitish" 2>/dev/null || true)"
  id="${id//$'\n'/}"
  id="${id#"${id%%[![:space:]]*}"}"
  id="${id%"${id##*[![:space:]]}"}"
  echo "$id"
}

tag_head_with_id() {
  local uuid="$1"
  git -c trailer.ifexists=replace commit --amend --no-edit --trailer "${GH_STACK_TRAILER}:${uuid}"
}

extract_entry_id() {
  local prefix="$1"
  local branch="$2"
  local id_part="${branch#${prefix}/}"
  echo "${id_part%/head}"
}

next_local_num() {
  local prefix="$1"
  local max=0
  local ref id_part num

  while IFS= read -r ref; do
    [ -z "$ref" ] && continue
    id_part="${ref#${prefix}/}"
    id_part="${id_part%/head}"
    id_part="${id_part%/base}"

    if [[ "$id_part" =~ ^local-([0-9]+)$ ]]; then
      num="${BASH_REMATCH[1]}"
    elif [[ "$id_part" =~ ^[0-9]+$ ]]; then
      num="$id_part"
    else
      continue
    fi

    if [ "$num" -gt "$max" ]; then
      max="$num"
    fi
  done < <(
    {
      git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true
      git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/base" 2>/dev/null || true
      git for-each-ref --format='%(refname:short)' "refs/remotes/*/${prefix}/*/head" 2>/dev/null || true
      git for-each-ref --format='%(refname:short)' "refs/remotes/*/${prefix}/*/base" 2>/dev/null || true
    } | sed -E 's|/base$|/head|' | sort -u
  )

  echo $((max + 1))
}

find_base_commit() {
  local prefix="$1"
  declare -A head_commits=()

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local sha="${line%% *}"
    head_commits["$sha"]=1
  done < <(git for-each-ref --format='%(objectname) %(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true)

  local commit
  local first=true
  while IFS= read -r commit; do
    if $first; then
      first=false
      continue
    fi
    if [ -n "${head_commits[$commit]:-}" ]; then
      echo "$commit"
      return 0
    fi
    local cid
    cid="$(commit_stack_id "$commit")"
    if [ -n "$cid" ]; then
      echo "$commit"
      return 0
    fi
  done < <(git rev-list --first-parent HEAD)

  fallback_base_commit
}

# Resolve the stack base when HEAD carries no existing stack entry. Origin is
# authoritative: we always prefer origin/T (the trunk T resolved from the
# repo's default branch) and only consult a local trunk when there is genuinely
# no remote to fetch from. The error paths are deliberately distinct so the
# common "I committed on trunk but forgot to fetch / push" cases each get an
# actionable message instead of one generic failure.
fallback_base_commit() {
  local trunk head_sha mb

  trunk="$(trunk_branch)"
  head_sha="$(git rev-parse HEAD)"

  # 1. origin/T known locally → base off it (origin is authoritative).
  if git rev-parse --verify "origin/${trunk}" >/dev/null 2>&1; then
    mb="$(git merge-base HEAD "origin/${trunk}")"
    if [ "$mb" = "$head_sha" ]; then
      die "HEAD has nothing beyond origin/${trunk} — commit first"
    fi
    echo "$mb"
    return 0
  fi

  # 2. origin/T missing but a remote exists → it just hasn't been fetched. Never
  #    silently fall back to local T here; fetching is the correct fix.
  if [ -n "$(git remote 2>/dev/null)" ]; then
    die "origin/${trunk} not found locally — run 'git fetch origin' and retry"
  fi

  # 3. No remote at all. Fall back to local T only when it is genuinely behind
  #    HEAD; never when they point at the same commit.
  if git rev-parse --verify "$trunk" >/dev/null 2>&1; then
    mb="$(git merge-base HEAD "$trunk")"
    if [ "$mb" != "$head_sha" ]; then
      echo "$mb"
      return 0
    fi
  fi

  die "stacked PRs need a GitHub remote; add origin and push ${trunk}"
}

list_entries() {
  local prefix trunk_ref_name raw_lines
  prefix="$(stack_prefix)"
  trunk_ref_name="$(trunk_ref)"
  raw_lines=""

  local head_branch id_part base_branch head_sha base_sha uuid sort_key
  while IFS= read -r head_branch; do
    [ -z "$head_branch" ] && continue
    id_part="$(extract_entry_id "$prefix" "$head_branch")"
    base_branch="${prefix}/${id_part}/base"
    if ! git rev-parse --verify "$base_branch" >/dev/null 2>&1; then
      die "missing base branch for ${head_branch}"
    fi
    head_sha="$(git rev-parse "$head_branch")"
    base_sha="$(git rev-parse "$base_branch")"
    uuid="$(commit_stack_id "$head_sha")"
    sort_key="$(git rev-list --count "${trunk_ref_name}..${head_sha}" 2>/dev/null || echo 0)"
    raw_lines+="${id_part}|${head_branch}|${base_branch}|${head_sha}|${base_sha}|${uuid}|${sort_key}"$'\n'
  done < <(git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true)

  if [ -n "$raw_lines" ]; then
    printf '%s' "$raw_lines" | sort -t'|' -k7 -n
  fi
}

load_entry_arrays() {
  local -n _ids=$1
  local -n _head_branches=$2
  local -n _base_branches=$3
  local -n _head_shas=$4
  local -n _base_shas=$5
  local -n _uuids=$6

  _ids=()
  _head_branches=()
  _base_branches=()
  _head_shas=()
  _base_shas=()
  _uuids=()

  local line id hb bb hs bs uuid sk
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    IFS='|' read -r id hb bb hs bs uuid sk <<< "$line"
    _ids+=("$id")
    _head_branches+=("$hb")
    _base_branches+=("$bb")
    _head_shas+=("$hs")
    _base_shas+=("$bs")
    _uuids+=("$uuid")
  done < <(list_entries)
}

find_commit_with_stack_id() {
  local uuid="$1"
  local upto="$2"
  local from="${3:-}"
  local commit cid

  if [ -n "$from" ]; then
  while IFS= read -r commit; do
    [ -z "$commit" ] && continue
    cid="$(commit_stack_id "$commit")"
    if [ "$cid" = "$uuid" ]; then
      echo "$commit"
      return 0
    fi
  done < <(git rev-list "${from}..${upto}" 2>/dev/null || true)
  else
    cid="$(commit_stack_id "$upto")"
    if [ "$cid" = "$uuid" ]; then
      echo "$(git rev-parse "$upto")"
      return 0
    fi
  fi
  return 1
}

# Populate the PR cache with a single `gh pr list` call. Best-effort: a hard
# failure (e.g. offline) leaves the cache empty so callers degrade to a safe
# local-only view where nothing is treated as merged.
#
# Scoping matters for correctness, not just speed: `gh pr list` returns a capped
# page, and a *partial* page is more dangerous than an empty one. If a merged
# PR's head branch is simply absent from the page, `entry_is_merged` returns
# false for an already-merged PR and `rebase` can re-parent a child onto a
# parent that has already left trunk — a silent miscompute, unlike the clean
# offline degrade. We therefore scope to the current user (the stack prefix is
# per-user, so `submit` always authors these PRs), raise the cap, and warn if we
# still hit it so the truncation can't pass unnoticed.
load_pr_cache() {
  PR_CACHE_LOADED=true
  local hb num state url
  local limit=500 count=0
  while IFS=$'\t' read -r hb num state url; do
    [ -z "$hb" ] && continue
    PR_STATE_CACHE["$hb"]="$state"
    PR_NUM_CACHE["$hb"]="$num"
    PR_URL_CACHE["$hb"]="$url"
    count=$((count + 1))
  done < <(gh pr list --state all --author "@me" --limit "$limit" \
    --json number,headRefName,state,url \
    --jq '.[] | [.headRefName, (.number|tostring), .state, .url] | @tsv' 2>/dev/null || true)

  if [ "$count" -ge "$limit" ]; then
    warn "PR cache hit the ${limit}-PR fetch cap; merged-state may be incomplete and rebase could mis-reparent silently — close/narrow stale PRs or raise the limit"
  fi
}

entry_pr_state() {
  echo "${PR_STATE_CACHE[$1]:-}"
}

entry_pr_number() {
  echo "${PR_NUM_CACHE[$1]:-}"
}

entry_pr_url() {
  echo "${PR_URL_CACHE[$1]:-}"
}

entry_is_merged() {
  [ "$(entry_pr_state "$1")" = "MERGED" ]
}

collect_tagged_commits() {
  local trunk_ref_name="$1"
  local prefix="$2"
  declare -A seen=()
  declare -A chosen=()
  local commit uuid branch tip sort_key

  # Head branch tips are authoritative for a UUID: after a rebase the rebased
  # copy lives on the head branch while the original (same UUID) may still sit on
  # the working branch. Prefer the head branch tip so doctor stays consistent.
  while IFS= read -r branch; do
    [ -z "$branch" ] && continue
    tip="$(git rev-parse "$branch" 2>/dev/null || true)"
    [ -z "$tip" ] && continue
    uuid="$(commit_stack_id "$tip")"
    if [ -n "$uuid" ] && [ -z "${seen[$uuid]:-}" ]; then
      seen["$uuid"]=1
      chosen["$uuid"]="$tip"
    fi
  done < <(git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true)

  # Remaining tagged commits reachable from HEAD that have no head branch tip.
  while IFS= read -r commit; do
    [ -z "$commit" ] && continue
    uuid="$(commit_stack_id "$commit")"
    if [ -n "$uuid" ] && [ -z "${seen[$uuid]:-}" ]; then
      seen["$uuid"]=1
      chosen["$uuid"]="$commit"
    fi
  done < <(git rev-list "${trunk_ref_name}..HEAD" 2>/dev/null || true)

  for uuid in "${!chosen[@]}"; do
    commit="${chosen[$uuid]}"
    sort_key="$(git rev-list --count "${trunk_ref_name}..${commit}" 2>/dev/null || echo 0)"
    printf '%s|%s|%s\n' "$uuid" "$commit" "$sort_key"
  done | sort -t'|' -k3 -n
}

expected_base_for_tagged_commit() {
  local commit="$1"
  local trunk_ref_name="$2"
  local prefix line uuid tagged_commit sort_key prev_commit=""

  prefix="$(stack_prefix)"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    IFS='|' read -r uuid tagged_commit sort_key <<< "$line"
    if [ "$tagged_commit" = "$commit" ]; then
      if [ -z "$prev_commit" ]; then
        trunk_sha
      else
        echo "$prev_commit"
      fi
      return
    fi
    prev_commit="$tagged_commit"
  done < <(collect_tagged_commits "$trunk_ref_name" "$prefix")
  trunk_sha
}
