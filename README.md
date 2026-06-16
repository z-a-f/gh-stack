# gh-stack

A [GitHub CLI extension](https://docs.github.com/en/github-cli/github-cli/creating-github-cli-extensions) for creating stacked pull requests from local commits.

## Requirements

- GitHub CLI (`gh`) authenticated
- Git >= 2.32 (for `git commit --trailer`)
- `uuidgen` (or `/proc/sys/kernel/random/uuid` on Linux)

## Install

```bash
gh extension install .
```

## Workflow

```bash
git checkout main
git pull

# Layer 1
touch file1 && git add . && git commit -m "Commit 1"
touch file2 && git add . && git commit -m "Commit 2"
gh stack

# Layer 2
touch file3 && git add . && git commit -m "Commit 3"
touch file4 && git add . && git commit -m "Commit 4"
gh stack

gh stack submit
```

`gh stack` amends HEAD with a `Gh-Stack-Id` trailer (UUID) and creates snapshot branches without moving your working branch, so you can keep committing.

## Branch naming

| Phase | Pattern |
|-------|---------|
| Before submit | `gh/<username>/local-<N>/base` and `gh/<username>/local-<N>/head` |
| After submit | `gh/<username>/<PR#>/base` and `gh/<username>/<PR#>/head` |

Each stack entry is a commit range from `base` (exclusive) to `head` (inclusive). PRs are opened with `--base` set to the entry's `/base` branch so reviewers see only that layer's diff.

## UUID trailers

Each entry's head commit carries a durable trailer:

```
Gh-Stack-Id: 0bd68c35-2be0-413e-a49a-eb4e16c4298c
```

The UUID survives rebases (it is replayed with the commit). `gh stack doctor` uses trailers to verify and repair branch pointers when branches drift.

## Commands

| Command | Description |
|---------|-------------|
| `gh stack` | Create a new `local-N/{base,head}` entry at HEAD |
| `gh stack submit` | Push, open PRs, rename branches to PR numbers, update stack list in bodies |
| `gh stack rebase` | Cascade-rebase entries onto updated parents |
| `gh stack sync` | Fetch, fast-forward trunk, rebase if needed, push, report PR state |
| `gh stack view [--json]` | Show stack status (JSON for agents) |
| `gh stack doctor [--fix]` | Verify integrity; `--fix` rebuilds branches from trailers |
| `gh stack unstack [--local]` | Delete stack branches (commits and trailers kept) |

### Rebase

```bash
gh stack rebase                  # Rebase entire stack
gh stack rebase --upstack        # Current entry to top
gh stack rebase --downstack      # Bottom to current entry
gh stack rebase --continue       # After resolving conflicts
gh stack rebase --abort          # Restore pre-rebase state
```

Exit code **3** on conflict — resolve files, `git add`, then `gh stack rebase --continue`.

### Sync

```bash
gh stack sync
gh stack sync --remote origin --prune
```

### Doctor

```bash
gh stack doctor
gh stack doctor --fix
```

`--fix` repoints stale branches and recreates missing ones from `Gh-Stack-Id` trailers. If branches were fully deleted, new `local-N` names are assigned (PR numbers are not recovered until the next `submit`).

## PR bodies

On submit, each PR body gets a **Stack** section: merged PRs show checkmark, open PRs show open box, current PR marked with arrow.

## Assumptions

- Single linear stack per user prefix (`gh/<username>/…`)
- `origin/<default-branch>` should be behind local commits for the first entry's base
- Do not manually move commits between entries; each `base`/`head` pair moves as one block during rebase

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Error (or doctor found issues without `--fix`) |
| 3 | Rebase conflict |
