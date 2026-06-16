#!/usr/bin/env bash
# Rebase engine: expected-base computation, state save/restore, and the cascade.
# This file is sourced by the gh-stack entry point; it is never executed directly.

expected_base_for_index() {
  local idx="$1"
  local -n heads_ref=$2
  local -n shas_ref=$3
  local trunk parent_idx

  trunk="$(trunk_sha)"
  if [ "$idx" -eq 0 ]; then
    echo "$trunk"
    return
  fi

  parent_idx=$((idx - 1))
  while [ "$parent_idx" -ge 0 ]; do
    if entry_is_merged "${heads_ref[$parent_idx]}"; then
      parent_idx=$((parent_idx - 1))
      continue
    fi
    echo "${shas_ref[$parent_idx]}"
    return
  done
  echo "$trunk"
}

entry_needs_rebase() {
  local idx="$1"
  local -n bases_ref=$2
  local -n heads_ref=$3
  local -n shas_ref=$4
  local expected

  if entry_is_merged "${heads_ref[$idx]}"; then
    return 1
  fi

  expected="$(expected_base_for_index "$idx" "$3" "$4")"
  [ "${bases_ref[$idx]}" != "$expected" ]
}

save_rebase_state() {
  local start_idx="$1"
  local current_idx="$2"
  local -n _ids=$3
  local -n _head_branches=$4
  local -n _base_branches=$5
  local -n _head_shas=$6
  local -n _base_shas=$7
  local -n _uuids=$8
  local orig_branch="$9"
  local i

  {
    echo "start_idx=${start_idx}"
    echo "current_idx=${current_idx}"
    echo "orig_branch=${orig_branch}"
    for i in "${!_ids[@]}"; do
      printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "${_ids[$i]}" "${_head_branches[$i]}" "${_base_branches[$i]}" \
        "${_head_shas[$i]}" "${_base_shas[$i]}" "${_uuids[$i]}" \
        "${_head_shas[$i]}" "${_base_shas[$i]}"
    done
  } > "$REBASE_STATE_FILE"
}

restore_rebase_state() {
  local line orig_branch=""
  local id hb bb hs bs uuid ohs obs

  if [ ! -f "$REBASE_STATE_FILE" ]; then
    return 0
  fi

  # Detach HEAD so branches in use by the worktree can be force-updated.
  git checkout --detach >/dev/null 2>&1 || true

  while IFS= read -r line; do
  case "$line" in
    start_idx=*|current_idx=*) ;;
    orig_branch=*) orig_branch="${line#orig_branch=}" ;;
    *)
      IFS='|' read -r id hb bb hs bs uuid ohs obs <<< "$line"
      if git show-ref --verify --quiet "refs/heads/${hb}"; then
        git branch -f "$hb" "$ohs"
      fi
      if git show-ref --verify --quiet "refs/heads/${bb}"; then
        git branch -f "$bb" "$obs"
      fi
      ;;
  esac
  done < "$REBASE_STATE_FILE"

  if [ -n "$orig_branch" ] && git show-ref --verify --quiet "refs/heads/${orig_branch}"; then
    git checkout "$orig_branch" >/dev/null 2>&1 || true
  fi
  rm -f "$REBASE_STATE_FILE"
}

finish_rebase_entry() {
  local head_branch="$1"
  local base_branch="$2"
  local expected_base="$3"
  local uuid="$4"
  local new_head

  if [ -n "$uuid" ]; then
    new_head="$(find_commit_with_stack_id "$uuid" HEAD "$expected_base" || true)"
    if [ -z "$new_head" ]; then
      new_head="$(git rev-parse HEAD)"
    fi
  else
    new_head="$(git rev-parse HEAD)"
  fi

  # Detach HEAD so the head branch (currently checked out by the rebase) can be
  # force-updated; git refuses to force-update a branch in use by a worktree.
  git checkout --detach "$new_head" >/dev/null 2>&1
  git branch -f "$head_branch" "$new_head"
  git branch -f "$base_branch" "$expected_base"
  FINISH_REBASE_RESULT="$new_head"
}

cascade_rebase() {
  local start_idx="${1:-0}"
  local end_idx="${2:--1}"
  local orig_branch
  local -a ent_ids ent_head_branches ent_base_branches ent_head_shas ent_base_shas ent_uuids
  local i expected_base old_base head_branch base_branch uuid new_head

  load_entry_arrays ent_ids ent_head_branches ent_base_branches ent_head_shas ent_base_shas ent_uuids

  if [ "${#ent_ids[@]}" -eq 0 ]; then
    return 0
  fi

  if [ "$end_idx" -lt 0 ]; then
    end_idx=$((${#ent_ids[@]} - 1))
  fi

  orig_branch="$(current_branch)"

  for ((i=0; i<${#ent_ids[@]}; i++)); do
    if [ "$i" -lt "$start_idx" ]; then
      continue
    fi
    if [ "$i" -gt "$end_idx" ]; then
      break
    fi

    head_branch="${ent_head_branches[$i]}"
    base_branch="${ent_base_branches[$i]}"
    old_base="${ent_base_shas[$i]}"
    uuid="${ent_uuids[$i]}"

    if entry_is_merged "$head_branch"; then
      info "Skipping merged entry ${ent_ids[$i]}"
      continue
    fi

    # expected_base_for_index walks down past merged ancestors to the nearest
    # unmerged parent (or trunk) using the live, in-loop head SHAs, so out-of-order
    # merges re-parent onto the correct ancestor rather than always onto trunk.
    expected_base="$(expected_base_for_index "$i" ent_head_branches ent_head_shas)"

    if [ "$old_base" = "$expected_base" ]; then
      if [ -n "$uuid" ]; then
        new_head="$(find_commit_with_stack_id "$uuid" "${ent_head_shas[$i]}" "$old_base" || true)"
        if [ -n "$new_head" ] && [ "$new_head" = "${ent_head_shas[$i]}" ]; then
          continue
        fi
      else
        continue
      fi
    fi

    git checkout "$head_branch" || die "cannot checkout ${head_branch} (resolve the working tree and retry)"
    if ! GIT_EDITOR=true git rebase --onto "$expected_base" "$old_base"; then
      save_rebase_state "$start_idx" "$i" ent_ids ent_head_branches ent_base_branches ent_head_shas ent_base_shas ent_uuids "$orig_branch"
      echo "✗ Rebase conflict in ${head_branch}" >&2
      git diff --name-only --diff-filter=U >&2 || true
      exit 3
    fi

    finish_rebase_entry "$head_branch" "$base_branch" "$expected_base" "$uuid"
    new_head="$FINISH_REBASE_RESULT"
    ent_head_shas[$i]="$new_head"
    ent_base_shas[$i]="$expected_base"
    info "Rebased ${ent_ids[$i]} onto $(git rev-parse --short "$expected_base")"
  done

  if [ -n "$orig_branch" ] && git show-ref --verify --quiet "refs/heads/${orig_branch}"; then
    git checkout "$orig_branch" >/dev/null 2>&1 || true
  fi
}

rebase_range_for_flags() {
  local mode="$1"
  local -a ids head_branches base_branches head_shas base_shas uuids
  local cur idx start=0 end=-1 found=false

  load_entry_arrays ids head_branches base_branches head_shas base_shas uuids
  if [ "${#ids[@]}" -eq 0 ]; then
    die "no stack entries found"
  fi

  cur="$(current_branch)"
  for idx in "${!head_branches[@]}"; do
    if [ "${head_branches[$idx]}" = "$cur" ] || [ "${base_branches[$idx]}" = "$cur" ]; then
      found=true
      break
    fi
  done

  if ! $found; then
    idx=$((${#ids[@]} - 1))
  fi

  case "$mode" in
    upstack) start="$idx"; end=$((${#ids[@]} - 1)) ;;
    downstack) start=0; end="$idx" ;;
    *) start=0; end=$((${#ids[@]} - 1)) ;;
  esac

  echo "${start} ${end}"
}
