# gh-stack

A [GitHub CLI extension](https://docs.github.com/en/github-cli/github-cli/creating-github-cli-extensions) for creating stacked pull requests from local commits.

## Install

```bash
gh extension install .
# or from a published repo:
# gh extension install owner/gh-stack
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

# Push branches, open PRs, rename branches to PR numbers
gh stack submit
```

After `gh stack`, branches are created without moving `HEAD`, so you can keep committing on your working branch.

## Branch naming

| Phase | Pattern |
|-------|---------|
| Before submit | `gh/<username>/local-<N>/base` and `gh/<username>/local-<N>/head` |
| After submit | `gh/<username>/<PR#>/base` and `gh/<username>/<PR#>/head` |

Each stack entry is a commit range from `base` (exclusive) to `head` (inclusive). The `base` of a new entry is placed on the first existing `head` branch found when walking down the log from `HEAD`; otherwise it falls back to `origin/<default-branch>`.

## Commands

| Command | Description |
|---------|-------------|
| `gh stack` | Snapshot the current commit range into a new `local-N/{base,head}` pair |
| `gh stack submit` | Push branches, create PRs, rename branches to PR numbers, update PR bodies with stack list |
| `gh stack --help` | Show usage |

## PR bodies

On submit, each PR body is updated with a **Stack** section listing all PRs in the stack. Merged PRs show ✅; open PRs show 🔲. The current PR is marked with ←.

## Assumptions

- Single linear stack per user prefix (`gh/<username>/…`)
- `origin/<default-branch>` should be behind your local commits (run `git pull` / push trunk first) so the first stack entry can find a trunk base
- Do not manually move commits between stack entries; each `base`/`head` pair is treated as one movable block
- Requires `gh` authenticated and a git remote for submit

## Out of scope (v1)

`rebase`, `sync`, `view`, and cleanup commands are not implemented yet.
