#!/usr/bin/env bash
# Command implementations dispatched by main.
# This file is sourced by the gh-stack entry point; it is never executed directly.

cmd_create() {
  require_git_repo
  acquire_stack_lock

  local prefix base_commit base_branch head_branch uuid existing_id

  prefix="$(stack_prefix)"

  existing_id="$(commit_stack_id HEAD)"
  if [ -n "$existing_id" ]; then
    die "current commit is already the head of entry ${existing_id}"
  fi

  # Attaching the trailer amends HEAD, which rewrites its SHA. That is safe only
  # while the commit is local: rewriting a pushed/shared commit is destructive
  # and it invalidates any GPG/SSH signature. Refuse if HEAD is already on a
  # remote-tracking branch.
  local remote_refs
  remote_refs="$(git branch -r --contains HEAD 2>/dev/null | sed 's/^[* ]*//' | paste -sd', ' - || true)"
  if [ -n "$remote_refs" ]; then
    die "HEAD $(git rev-parse --short HEAD) is already pushed (on: ${remote_refs}); tagging amends and rewrites it. Tag only local, unpushed commits."
  fi

  base_commit="$(find_base_commit "$prefix")"

  # The UUID is the entry's permanent identity for life: it is the Gh-Stack-Id
  # trailer value and also names both branches. Branches are never renamed, so
  # the PR number lives only in metadata (PR cache + PR-body section).
  uuid="$(gen_uuid)"

  base_branch="${prefix}/${uuid}/base"
  head_branch="${prefix}/${uuid}/head"

  if git show-ref --verify --quiet "refs/heads/${base_branch}"; then
    die "branch already exists: ${base_branch}"
  fi
  if git show-ref --verify --quiet "refs/heads/${head_branch}"; then
    die "branch already exists: ${head_branch}"
  fi

  tag_head_with_id "$uuid"
  git branch "$base_branch" "$base_commit"
  git branch "$head_branch" HEAD

  info "Created stack entry ${uuid}"
  echo "  id:   ${uuid}" >&2
  echo "  base: ${base_branch} @ $(git rev-parse --short "$base_commit")" >&2
  echo "  head: ${head_branch} @ $(git rev-parse --short HEAD)" >&2
}

cmd_submit() {
  require_git_repo
  acquire_stack_lock

  local prefix remote
  local -a entry_ids head_branches base_branches head_shas base_shas uuids
  local -a pr_numbers pr_titles pr_bodies
  local i head_branch base_branch head_sha base_sha pr_num title body pr_url commit_count

  prefix="$(stack_prefix)"
  remote="$(remote_name)"

  load_entry_arrays entry_ids head_branches base_branches head_shas base_shas uuids

  if [ "${#entry_ids[@]}" -eq 0 ]; then
    die "no stack entries found under ${prefix}"
  fi

  # Fetch first so --force-with-lease in push_stack_branches is evaluated against
  # fresh remote-tracking refs rather than a stale lease.
  info "Fetching from ${remote}..."
  git fetch "$remote"
  load_pr_cache

  push_stack_branches "$remote"

  local pr_base
  for i in "${!entry_ids[@]}"; do
    head_branch="${head_branches[$i]}"
    base_branch="${base_branches[$i]}"
    head_sha="${head_shas[$i]}"
    base_sha="${base_shas[$i]}"

    # Decide create-vs-reuse per entry from the PR cache, keyed by head branch.
    # Head branches never change name, so a cache hit means this entry already
    # has an open/closed PR we should reuse; a miss means we open a new one. This
    # makes a re-run of submit a no-op (every entry resolves to its existing PR).
    pr_num="$(entry_pr_number "$head_branch")"
    if [ -n "$pr_num" ]; then
      body="$(gh pr view "$pr_num" --json body --jq .body)"
      title="$(gh pr view "$pr_num" --json title --jq .title)"
      info "PR #${pr_num} for ${head_branch} is up to date"
    else
      commit_count="$(git rev-list --count "${base_sha}..${head_sha}")"
      title="$(git log -1 --format=%s "$head_sha")"
      if [ "$commit_count" -eq 1 ]; then
        body="$(git log -1 --format=%b "$head_sha")"
      else
        # Multi-commit entries default to the head commit's subject as the title
        # and an empty body; edit the PR afterward if you want a richer summary.
        body=""
      fi

      # The bottom entry targets the real trunk branch so it can merge into the
      # default branch; higher entries target the parent's head branch so GitHub
      # auto-retargets a child to trunk once its parent merges. Because head
      # branch names are stable, that auto-retarget keeps working across merges.
      if [ "$i" -eq 0 ]; then
        pr_base="$(trunk_branch)"
      else
        pr_base="${head_branches[$((i - 1))]}"
      fi

      # Capture the create result and check its own exit status explicitly:
      # `set -o pipefail` is active, so piping straight into `tail` would mask a
      # create failure as a stray PR number (or abort mid-loop). Fail loudly here
      # instead and let the user re-run submit (which is now idempotent).
      if ! pr_url="$(gh pr create --base "$pr_base" --head "$head_branch" --title "$title" --body "$body")"; then
        die "failed to create PR for ${head_branch} (base: ${pr_base}); fix the error and re-run 'gh stack submit'"
      fi
      pr_url="$(printf '%s\n' "$pr_url" | tail -1)"
      pr_num="${pr_url##*/}"
      info "Created PR #${pr_num} for ${head_branch} (base: ${pr_base})"
    fi

    pr_numbers+=("$pr_num")
    pr_titles+=("$title")
    pr_bodies+=("$body")
  done

  local -a stack_lines=()
  for i in "${!pr_numbers[@]}"; do
    pr_num="${pr_numbers[$i]}"
    local merged="false"
    if [ "$(entry_pr_state "${head_branches[$i]}")" = "MERGED" ]; then
      merged="true"
    fi
    stack_lines+=("${pr_num}"$'\t'"${pr_titles[$i]}"$'\t'"${merged}")
  done

  for i in "${!pr_numbers[@]}"; do
    pr_num="${pr_numbers[$i]}"
    local stack_section new_body
    stack_section="$(build_stack_section "$pr_num" "${stack_lines[@]}")"
    new_body="$(append_stack_to_body "${pr_bodies[$i]}" "$stack_section")"
    gh pr edit "$pr_num" --body "$new_body" >/dev/null
  done

  info "Submitted ${#pr_numbers[@]} pull request(s)"
  info "If submit was interrupted mid-way, re-run it; 'gh stack doctor --fix' reconciles branches"
}

cmd_doctor() {
  require_git_repo

  local fix=false dry_run=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --fix) fix=true; shift ;;
      --dry-run) dry_run=true; shift ;;
      *) die "unknown flag: $1" ;;
    esac
  done

  if $dry_run && ! $fix; then
    die "--dry-run only applies together with --fix"
  fi

  # Only an applied --fix mutates refs; a --fix --dry-run preview is read-only.
  if $fix && ! $dry_run; then
    acquire_stack_lock
  fi

  local prefix trunk_ref_name issues=0
  local uuid commit sort_key line expected_base
  declare -A uuid_commits=()
  declare -A uuid_to_head_branch=()
  declare -A head_branch_sha=()
  declare -A seen_head_branches=()

  prefix="$(stack_prefix)"
  trunk_ref_name="$(trunk_ref)"

  # The "no merge commits inside a stack" assumption is load-bearing: base
  # discovery walks --first-parent, so a merge commit in the range silently
  # breaks it. It is not auto-repairable (the user must flatten history), so we
  # only report it.
  local merge_commit
  while IFS= read -r merge_commit; do
    [ -z "$merge_commit" ] && continue
    echo "✗ merge commit $(git rev-parse --short "$merge_commit") in stack range (breaks --first-parent base discovery; rebase to flatten it out)" >&2
    issues=$((issues + 1))
  done < <(git rev-list --merges "${trunk_ref_name}..HEAD" 2>/dev/null || true)

  local head_branch id_part base_branch head_sha base_sha
  while IFS= read -r head_branch; do
    [ -z "$head_branch" ] && continue
    seen_head_branches["$head_branch"]=1
    id_part="$(extract_entry_id "$prefix" "$head_branch")"
    base_branch="${prefix}/${id_part}/base"
    head_sha="$(git rev-parse "$head_branch" 2>/dev/null || true)"
    head_branch_sha["$head_branch"]="$head_sha"
    uuid="$(commit_stack_id "$head_sha")"
    if [ -n "$uuid" ]; then
      if [ -n "${uuid_to_head_branch[$uuid]:-}" ]; then
        echo "✗ duplicate head branches for UUID ${uuid}" >&2
        issues=$((issues + 1))
      fi
      uuid_to_head_branch["$uuid"]="$head_branch"
    fi
    if git rev-parse --verify "$base_branch" >/dev/null 2>&1; then
      base_sha="$(git rev-parse "$base_branch")"
    else
      echo "✗ missing base branch for ${head_branch}" >&2
      issues=$((issues + 1))
      if $fix; then
        expected_base="$(expected_base_for_tagged_commit "$head_sha" "$trunk_ref_name")"
        if $dry_run; then
          info "[dry-run] would create ${prefix}/${id_part}/base @ $(git rev-parse --short "$expected_base")"
        else
          git branch "${prefix}/${id_part}/base" "$expected_base"
          info "Created missing ${prefix}/${id_part}/base"
        fi
      fi
    fi
  done < <(git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true)

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    IFS='|' read -r uuid commit sort_key <<< "$line"
    if [ -n "${uuid_commits[$uuid]:-}" ]; then
      echo "✗ duplicate UUID ${uuid} on multiple commits" >&2
      issues=$((issues + 1))
      continue
    fi
    uuid_commits["$uuid"]="$commit"

    expected_base="$(expected_base_for_tagged_commit "$commit" "$trunk_ref_name")"
    local hb="${uuid_to_head_branch[$uuid]:-}"
    local id base_b

    if [ -z "$hb" ]; then
      echo "✗ untracked tagged commit ${uuid} @ $(git rev-parse --short "$commit") (no head branch)" >&2
      issues=$((issues + 1))
      if $fix; then
        # Mint branches from the commit's own trailer UUID — the entry's durable
        # identity — never a fresh local-N.
        base_b="${prefix}/${uuid}/base"
        hb="${prefix}/${uuid}/head"
        if $dry_run; then
          info "[dry-run] would create ${hb} @ $(git rev-parse --short "$commit") and ${base_b} @ $(git rev-parse --short "$expected_base")"
        else
          git branch "$base_b" "$expected_base"
          git branch "$hb" "$commit"
          head_branch_sha["$hb"]="$commit"
          uuid_to_head_branch["$uuid"]="$hb"
          info "Created ${hb} and ${base_b}"
        fi
      fi
      continue
    fi

    local current_sha
    current_sha="$(git rev-parse "$hb" 2>/dev/null || true)"
    if [ "$current_sha" != "$commit" ]; then
      echo "✗ stale head branch ${hb} (points to ${current_sha:-none}, tag at ${commit})" >&2
      issues=$((issues + 1))
      if $fix; then
        if $dry_run; then
          info "[dry-run] would repoint ${hb} -> $(git rev-parse --short "$commit")"
        else
          git branch -f "$hb" "$commit"
          head_branch_sha["$hb"]="$commit"
          info "Repointed ${hb}"
        fi
      fi
    fi

    id="$(extract_entry_id "$prefix" "$hb")"
    base_b="${prefix}/${id}/base"
    if git rev-parse --verify "$base_b" >/dev/null 2>&1; then
      base_sha="$(git rev-parse "$base_b")"
      if [ "$base_sha" != "$expected_base" ]; then
        echo "✗ misaligned base ${base_b} (expected $(git rev-parse --short "$expected_base"))" >&2
        issues=$((issues + 1))
        if $fix; then
          if $dry_run; then
            info "[dry-run] would repoint ${base_b} -> $(git rev-parse --short "$expected_base")"
          else
            git branch -f "$base_b" "$expected_base"
            info "Repointed ${base_b}"
          fi
        fi
      fi
    fi

    local tip_uuid current_tip_sha
    current_tip_sha="$(git rev-parse "$hb" 2>/dev/null || true)"
    tip_uuid="$(commit_stack_id "$current_tip_sha")"
    if [ -z "$tip_uuid" ]; then
      echo "⚠ head branch ${hb} has no ${GH_STACK_TRAILER} trailer" >&2
      issues=$((issues + 1))
    fi
  done < <(collect_tagged_commits "$trunk_ref_name" "$prefix")

  while IFS= read -r head_branch; do
    [ -z "$head_branch" ] && continue
    local current_sha
    current_sha="$(git rev-parse "$head_branch" 2>/dev/null || true)"
    uuid="$(commit_stack_id "$current_sha")"
    if [ -z "$uuid" ]; then
      echo "⚠ head branch ${head_branch} missing ${GH_STACK_TRAILER} trailer" >&2
      issues=$((issues + 1))
    elif [ -z "${uuid_commits[$uuid]:-}" ]; then
      echo "✗ orphaned head branch ${head_branch} (no matching tagged commit in range)" >&2
      issues=$((issues + 1))
    fi
  done < <(git for-each-ref --format='%(refname:short)' "refs/heads/${prefix}/*/head" 2>/dev/null || true)

  if [ "$issues" -eq 0 ]; then
    info "Stack is healthy"
    return 0
  fi

  if $fix && $dry_run; then
    warn "${issues} issue(s) found; previewed repair plan (no changes made) — re-run with --fix to apply"
  elif $fix; then
    warn "${issues} issue(s) found; applied fixes where possible — re-run doctor"
  else
    warn "${issues} issue(s) found — run 'gh stack doctor --fix' to repair (add --dry-run to preview)"
  fi
  exit 1
}

cmd_rebase() {
  require_git_repo
  acquire_stack_lock

  local mode="all" action="run" remote=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --upstack) mode="upstack"; shift ;;
      --downstack) mode="downstack"; shift ;;
      --continue) action="continue"; shift ;;
      --abort) action="abort"; shift ;;
      --remote) remote="${2:-}"; shift 2 ;;
      *) die "unknown flag: $1" ;;
    esac
  done

  if [ -n "$remote" ]; then
    git fetch "$remote"
  fi

  # Snapshot merged-state once; the rebase core reads only this cache so the
  # operation stays local and deterministic (and works offline).
  load_pr_cache

  if [ "$action" = "abort" ]; then
    if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
      git rebase --abort || true
    fi
    restore_rebase_state
    info "Rebase aborted"
    return 0
  fi

  if [ "$action" = "continue" ]; then
    if [ ! -f "$REBASE_STATE_FILE" ]; then
      die "no rebase in progress"
    fi
    local start_idx current_idx orig_branch line
    start_idx=0
    current_idx=0
    orig_branch=""
    while IFS= read -r line; do
      case "$line" in
        start_idx=*) start_idx="${line#start_idx=}" ;;
        current_idx=*) current_idx="${line#current_idx=}" ;;
        orig_branch=*) orig_branch="${line#orig_branch=}" ;;
      esac
    done < "$REBASE_STATE_FILE"

    if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
      if ! GIT_EDITOR=true git rebase --continue; then
        exit 3
      fi
    fi

    local -a ids head_branches base_branches head_shas base_shas uuids
    load_entry_arrays ids head_branches base_branches head_shas base_shas uuids
    local expected_base uuid new_head
    expected_base="$(expected_base_for_index "$current_idx" head_branches head_shas)"
    uuid="${uuids[$current_idx]}"
    finish_rebase_entry "${head_branches[$current_idx]}" "${base_branches[$current_idx]}" "$expected_base" "$uuid"
    new_head="$FINISH_REBASE_RESULT"
    head_shas[$current_idx]="$new_head"
    base_shas[$current_idx]="$expected_base"
    rm -f "$REBASE_STATE_FILE"

    local end_idx=$((${#ids[@]} - 1))
    cascade_rebase $((current_idx + 1)) "$end_idx"

    if [ -n "$orig_branch" ] && git show-ref --verify --quiet "refs/heads/${orig_branch}"; then
      git checkout "$orig_branch" >/dev/null 2>&1 || true
    fi
    info "Rebase continued"
    return 0
  fi

  require_clean_worktree

  local range start end
  range="$(rebase_range_for_flags "$mode")"
  start="${range%% *}"
  end="${range#* }"
  cascade_rebase "$start" "$end"
  info "Stack rebased"
}

cmd_sync() {
  require_git_repo
  acquire_stack_lock

  local remote prune=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --remote) remote="${2:-}"; shift 2 ;;
      --prune) prune=true; shift ;;
      *) die "unknown flag: $1" ;;
    esac
  done

  if [ -z "$remote" ]; then
    remote="$(remote_name)"
  fi

  require_clean_worktree

  local trunk trunk_ref_name trunk_remote_sha local_trunk_sha
  trunk="$(trunk_branch)"
  trunk_ref_name="$(trunk_ref)"

  info "Fetching from ${remote}..."
  git fetch "$remote"
  load_pr_cache

  if git rev-parse --verify "${remote}/${trunk}" >/dev/null 2>&1; then
    trunk_remote_sha="$(git rev-parse "${remote}/${trunk}")"
    if git show-ref --verify --quiet "refs/heads/${trunk}"; then
      local_trunk_sha="$(git rev-parse "${trunk}")"
      if [ "$trunk_remote_sha" = "$local_trunk_sha" ]; then
        info "Trunk ${trunk} is up to date"
      elif git merge-base --is-ancestor "$local_trunk_sha" "$trunk_remote_sha"; then
        git branch -f "$trunk" "$trunk_remote_sha"
        info "Trunk ${trunk} fast-forwarded to $(git rev-parse --short "$trunk_remote_sha")"
      else
        warn "Trunk ${trunk} has diverged from ${remote}/${trunk}"
      fi
    fi
  fi

  local -a ids head_branches base_branches head_shas base_shas uuids
  load_entry_arrays ids head_branches base_branches head_shas base_shas uuids

  local needs=false i
  for i in "${!ids[@]}"; do
    if entry_needs_rebase "$i" base_shas head_branches head_shas; then
      needs=true
      break
    fi
  done

  if $needs; then
    cascade_rebase 0 -1
  fi

  push_stack_branches "$remote"

  for i in "${!ids[@]}"; do
    local state pr_num
    state="$(entry_pr_state "${head_branches[$i]}")"
    pr_num="$(entry_pr_number "${head_branches[$i]}")"
    [ -z "$pr_num" ] && pr_num="?"
    if [ "$state" = "MERGED" ]; then
      info "PR #${pr_num} (${ids[$i]}) — merged"
      if $prune; then
        git branch -D "${base_branches[$i]}" 2>/dev/null || true
        git branch -D "${head_branches[$i]}" 2>/dev/null || true
        info "Pruned ${head_branches[$i]}"
      fi
    elif [ -n "$state" ]; then
      info "PR #${pr_num} (${ids[$i]}) — ${state,,}"
    else
      info "${ids[$i]} — no PR"
    fi
  done

  info "Stack synced"
}

cmd_view() {
  require_git_repo

  local json=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=true; shift ;;
      *) die "unknown flag: $1" ;;
    esac
  done

  local prefix trunk cur
  local -a ids head_branches base_branches head_shas base_shas uuids
  prefix="$(stack_prefix)"
  trunk="$(trunk_branch)"
  cur="$(current_branch)"

  load_entry_arrays ids head_branches base_branches head_shas base_shas uuids
  load_pr_cache

  if ! $json; then
    echo "Stack under ${prefix} (trunk: ${trunk})"
    echo ""
  fi

  if $json; then
    local branches_json="" first=true
    local i id hb bb hs bs uuid needs pr_json state pr_num url is_cur is_merged icon

    for i in "${!ids[@]}"; do
      id="${ids[$i]}"
      hb="${head_branches[$i]}"
      bb="${base_branches[$i]}"
      hs="${head_shas[$i]}"
      bs="${base_shas[$i]}"
      uuid="${uuids[$i]}"
      needs=false
      if entry_needs_rebase "$i" base_shas head_branches head_shas; then
        needs=true
      fi
      is_cur=false
      [ "$cur" = "$hb" ] || [ "$cur" = "$bb" ] && is_cur=true
      state="$(entry_pr_state "$hb")"
      is_merged=false
      [ "$state" = "MERGED" ] && is_merged=true
      pr_json="null"
      pr_num="$(entry_pr_number "$hb")"
      if [ -n "$pr_num" ]; then
        url="$(entry_pr_url "$hb")"
        pr_json="{\"number\":${pr_num},\"url\":\"$(json_escape "$url")\",\"state\":\"$(json_escape "$state")\"}"
      fi
      $first || branches_json+=","
      first=false
      branches_json+="{\"name\":\"$(json_escape "$hb")\",\"id\":\"$(json_escape "$id")\",\"uuid\":\"$(json_escape "$uuid")\",\"head\":\"${hs}\",\"base\":\"${bs}\",\"isCurrent\":${is_cur},\"isMerged\":${is_merged},\"needsRebase\":${needs},\"pr\":${pr_json}}"
    done
    printf '{"trunk":"%s","prefix":"%s","currentBranch":"%s","branches":[%s]}\n' \
      "$(json_escape "$trunk")" "$(json_escape "$prefix")" "$(json_escape "$cur")" "$branches_json"
    return 0
  fi

  local i id hb state pr_num needs marker icon
  for i in "${!ids[@]}"; do
    id="${ids[$i]}"
    hb="${head_branches[$i]}"
    state="$(entry_pr_state "$hb")"
    pr_num="$(entry_pr_number "$hb")"
    needs=false
    entry_needs_rebase "$i" base_shas head_branches head_shas && needs=true
    marker=""
    [ "$cur" = "$hb" ] || [ "$cur" = "${base_branches[$i]}" ] && marker=" ←"
    if [ "$state" = "MERGED" ]; then
      icon="✅"
    else
      icon="🔲"
    fi
    if [ -n "$pr_num" ]; then
      echo "${icon} #${pr_num} ${id} (${hb})${marker}"
    else
      echo "${icon} ${id} (${hb})${marker}"
    fi
    echo "   head: $(git rev-parse --short "${head_shas[$i]}")  base: $(git rev-parse --short "${base_shas[$i]}")  uuid: ${uuids[$i]:-none}"
    $needs && echo "   ⚠ needs rebase"
  done

  if [ "${#ids[@]}" -eq 0 ]; then
    warn "No stack entries under ${prefix}"
  fi
}

cmd_unstack() {
  require_git_repo
  acquire_stack_lock

  local local_only=false remote
  while [ $# -gt 0 ]; do
    case "$1" in
      --local) local_only=true; shift ;;
      *) die "unknown flag: $1" ;;
    esac
  done

  local prefix
  local -a ids head_branches base_branches head_shas base_shas uuids
  local -a delete_refs=()
  local i

  prefix="$(stack_prefix)"
  load_entry_arrays ids head_branches base_branches head_shas base_shas uuids

  if [ "${#ids[@]}" -eq 0 ]; then
    die "no stack entries found under ${prefix}"
  fi

  for i in "${!base_branches[@]}"; do
    delete_refs+=("${base_branches[$i]}")
    delete_refs+=("${head_branches[$i]}")
    if git show-ref --verify --quiet "refs/heads/${base_branches[$i]}"; then
      git branch -D "${base_branches[$i]}"
    fi
    if git show-ref --verify --quiet "refs/heads/${head_branches[$i]}"; then
      git branch -D "${head_branches[$i]}"
    fi
  done

  if ! $local_only; then
    remote="$(remote_name)"
    if git remote get-url "$remote" >/dev/null 2>&1; then
      info "Deleting remote branches on ${remote}..."
      git push "$remote" --delete "${delete_refs[@]}" 2>/dev/null || warn "some remote branches could not be deleted"
    fi
  fi

  info "Unstacked ${#ids[@]} entr(ies); commits and ${GH_STACK_TRAILER} trailers preserved"
  if ! $local_only; then
    warn "Deleting a head branch closes its open PR on GitHub — any PRs for these branches are now closed; reopen on GitHub if needed"
  fi
}
