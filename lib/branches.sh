#!/usr/bin/env bash
# Branch rename/push operations and PR-body stack-section rendering.
# This file is sourced by the gh-stack entry point; it is never executed directly.

rename_remote_branch() {
  local repo="$1"
  local old_name="$2"
  local new_name="$3"
  local encoded
  encoded="$(url_encode_branch "$old_name")"
  gh api -X POST "repos/${repo}/branches/${encoded}/rename" -f new_name="$new_name" >/dev/null
}

rename_local_branch() {
  local old_name="$1"
  local new_name="$2"
  if git show-ref --verify --quiet "refs/heads/${old_name}"; then
    git branch -m "$old_name" "$new_name"
  fi
}

push_stack_branches() {
  local remote="$1"
  local -a ids head_branches base_branches head_shas base_shas uuids
  local -a push_refs=()
  local i

  load_entry_arrays ids head_branches base_branches head_shas base_shas uuids
  for i in "${!base_branches[@]}"; do
    if entry_is_merged "${head_branches[$i]}"; then
      continue
    fi
    push_refs+=("${base_branches[$i]}")
    push_refs+=("${head_branches[$i]}")
  done

  if [ "${#push_refs[@]}" -eq 0 ]; then
    return 0
  fi

  info "Pushing ${#push_refs[@]} branches to ${remote}..."
  git push --atomic --force-with-lease "$remote" "${push_refs[@]}"
}

build_stack_section() {
  local current_pr="$1"
  shift
  local line icon merged title num arg
  local section="${STACK_MARKER}"$'\n'"${STACK_HEADING}"$'\n'

  for arg in "$@"; do
    IFS=$'\t' read -r num title merged <<< "$arg"
    [ -z "$num" ] && continue
    if [ "$merged" = "true" ]; then
      icon="✅"
    else
      icon="🔲"
    fi
    line="- ${icon} #${num} ${title}"
    if [ "$num" = "$current_pr" ]; then
      line="${line} ←"
    fi
    section+="${line}"$'\n'
  done

  printf '%s' "$section"
}

append_stack_to_body() {
  local original_body="$1"
  local stack_section="$2"
  local body="$original_body"

  if [[ "$body" == *"${STACK_MARKER}"* ]]; then
    body="${body%%${STACK_MARKER}*}"
  fi

  body="${body%"${body##*[![:space:]]}"}"

  if [ -n "$body" ]; then
    printf '%s\n\n%s' "$body" "$stack_section"
  else
    printf '%s' "$stack_section"
  fi
}
