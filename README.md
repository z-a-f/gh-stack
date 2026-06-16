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

## Project structure

The extension is split into a thin entry point plus sourced library modules. `gh extension install` ships the whole repo, so the entry point resolves its own real path (following symlinks) and sources `lib/*.sh` at runtime:

| Path | Responsibility |
|------|----------------|
| `gh-stack` | Entry point: resolves its directory, sources `lib/*.sh`, runs the `main` command dispatcher |
| `lib/core.sh` | Constants, globals, output helpers (`die`/`info`/`warn`), `usage`, git/repo helpers, `json_escape` |
| `lib/model.sh` | Stack/trailer helpers, entry discovery, `load_entry_arrays`, PR metadata cache |
| `lib/rebase.sh` | Rebase engine (`cascade_rebase`) and rebase-state save/restore/finish |
| `lib/branches.sh` | Branch push operations and PR-body stack-section rendering |
| `lib/commands.sh` | `cmd_*` implementations for each subcommand |
| `script/check.sh` | Smoke/syntax check (`bash -n` on all files + `gh-stack --help`) |

Run `script/check.sh` after editing any of these files.

See [ARCHITECTURE.md](ARCHITECTURE.md) for a detailed walkthrough of the design, data model, and per-command flow diagrams.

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

Each entry's branches are named from its `Gh-Stack-Id` trailer UUID, assigned once at create time and **never renamed**:

| Branch | Pattern |
|--------|---------|
| Base | `gh/<username>/<uuid>/base` |
| Head | `gh/<username>/<uuid>/head` |

The name is stable for the entry's whole life — there is no `local-N`-before-submit / PR-number-after-submit distinction. The PR number is metadata (it lives in the PR and the PR-body stack section), never in a branch name. This is deliberate: GitHub *closes* any open PR whose head branch is renamed, so renaming branches to PR numbers (the previous design) closed the PRs it had just created.

Each stack entry is a commit range from `base` (exclusive) to `head` (inclusive).

### PR targeting

PRs are opened so each review shows only that layer's diff **and** the merge path into the default branch stays open:

- The **bottom** entry targets the real trunk branch (e.g. `main`), so merging it advances the default branch.
- Every **higher** entry targets the parent entry's `head` branch directly. When a parent merges, GitHub auto-retargets the child onto trunk.

The `<uuid>/base` branches are kept as local bookkeeping refs used by `rebase`/`doctor`; they are no longer the PR base.

## UUID trailers

Each entry's head commit carries a durable trailer:

```
Gh-Stack-Id: 0bd68c35-2be0-413e-a49a-eb4e16c4298c
```

The UUID survives rebases (it is replayed with the commit). `gh stack doctor` uses trailers to verify and repair branch pointers when branches drift.

## Commands

| Command | Description |
|---------|-------------|
| `gh stack` | Create a new `<uuid>/{base,head}` entry at HEAD |
| `gh stack submit` | Push branches, create/update PRs (idempotent), update stack list in bodies |
| `gh stack rebase` | Cascade-rebase entries onto updated parents |
| `gh stack sync` | Fetch, fast-forward trunk, rebase if needed, push, report PR state |
| `gh stack view [--json]` | Show stack status (JSON for agents) |
| `gh stack doctor [--fix [--dry-run]]` | Verify integrity; `--fix` rebuilds branches from trailers, `--dry-run` previews the plan |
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
gh stack doctor --fix --dry-run   # preview the repair plan, change nothing
```

`--fix` repoints stale branches and recreates missing ones from `Gh-Stack-Id` trailers. If branches were fully deleted, they are recreated under the same `<uuid>` name from the commit's trailer, so the original entry identity is recovered (the PR association reattaches on the next `submit` via the head-branch cache lookup). `--fix --dry-run` prints exactly which branches it would create or repoint without touching anything — useful since the repair is driven by the same ordering heuristics it is checking. `doctor` also flags merge commits inside the stack range, which break `--first-parent` base discovery (these are reported, not auto-repaired).

`doctor --fix` is also the recovery path if `submit` is interrupted part-way (some branches pushed, some PRs created). Re-running `submit` is safe and idempotent — it reuses existing PRs (matched by head branch) and only creates the missing ones; `doctor --fix` reconciles any leftover branch drift.

## Editing a commit in the middle of the stack

Head branches are pinned to the commit they were created from, so amending a middle entry needs the head branch repointed before the rest of the stack can move:

```bash
git checkout gh/<username>/<id>/head   # check out the entry you want to edit
# ...make your edits...
git commit --amend                     # amend keeps the Gh-Stack-Id trailer on the tip
gh stack rebase --upstack              # propagate the new commit to entries above
```

Amend (rather than a fresh commit) so the `Gh-Stack-Id` trailer stays on the branch tip; `rebase` then re-parents every higher entry onto the new head, and `doctor` stays green.

## Network and offline behavior

- `rebase` is a pure local operation. It snapshots PR/merged state once (a single `gh pr list`) and reads only that snapshot; it makes no per-entry API calls and still works offline (offline simply means nothing is treated as merged).
- `view`, `sync`, and `submit` likewise load PR metadata with one `gh pr list` rather than per-entry `gh pr view` calls.
- The PR snapshot is scoped (`--author "@me"`) with a high fetch cap, and warns if it hits the cap. A *fully* empty cache (offline) is safe — nothing is treated as merged — but a *truncated* cache is not: a merged PR missing from the page reads as unmerged, so heed the truncation warning to avoid silently mis-reparenting.
- Mutating commands (`rebase`, `sync`) require a clean working tree.

## PR bodies

On submit, each PR body gets a stack section (delimited by an invisible `<!-- gh-stack -->` marker so it never collides with your own headings): merged PRs show a checkmark, open PRs an open box, and the current PR an arrow.

Single-commit entries use the commit subject as the PR title and its body as the PR body. Multi-commit entries use the head commit's subject as the title and an empty body — edit the PR afterward for a richer summary.

## Assumptions

- Single linear stack per user prefix (`gh/<username>/…`)
- `origin/<default-branch>` should be behind local commits for the first entry's base
- Do not manually move commits between entries; each `base`/`head` pair moves as one block during rebase
- History is assumed first-parent-linear within the stack range; merge commits inside a stack are not supported
- Single writer per repo: mutating commands (`create`, `submit`, `rebase`, `sync`, `unstack`, `doctor --fix`) take an exclusive `flock` on `<git-dir>/gh-stack.lock`, so a second concurrent invocation fails fast instead of racing
- Commits must be local and unpushed when first tagged: `gh stack` amends HEAD to attach the trailer (a SHA rewrite), so it refuses if HEAD is already pushed. The amend also invalidates GPG/SSH signatures; signing interaction is unsupported

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Error (or doctor found issues without `--fix`) |
| 3 | Rebase conflict |
