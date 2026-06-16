#!/usr/bin/env bash
# Lightweight smoke/syntax check for the gh-stack extension.
# Verifies every shell file parses and that the entry point sources its modules
# and dispatches --help end-to-end (no git repo or gh auth required).
set -euo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0

echo "==> Syntax check (bash -n)"
files=("gh-stack")
while IFS= read -r f; do
  files+=("$f")
done < <(find lib -name '*.sh' -type f | sort)

for f in "${files[@]}"; do
  if bash -n "$f"; then
    echo "  ok: $f"
  else
    echo "  FAIL: $f"
    fail=1
  fi
done

if command -v shellcheck >/dev/null 2>&1; then
  echo "==> shellcheck (non-fatal)"
  shellcheck -x "${files[@]}" || echo "  (shellcheck reported issues; not failing the check)"
else
  echo "==> shellcheck not installed; skipping"
fi

echo "==> Smoke test: ./gh-stack --help"
help_out="$(./gh-stack --help)"
if printf '%s' "$help_out" | grep -q 'Usage:'; then
  echo "  ok: --help printed usage"
else
  echo "  FAIL: --help did not print usage"
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "All checks passed."
else
  echo "Some checks failed." >&2
  exit 1
fi
