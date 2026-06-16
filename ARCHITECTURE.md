# gh-stack Architecture

`gh-stack` is a [GitHub CLI extension](https://docs.github.com/en/github-cli/github-cli/creating-github-cli-extensions) written entirely in Bash that lets you build **stacked pull requests** from a normal linear sequence of local commits. The core idea: you keep committing on one branch as usual, and the tool manages a set of hidden bookkeeping branches plus durable commit trailers that let it slice your history into independently-reviewable PR layers — and rebuild that structure if anything drifts.

## High-level model

A **stack** is an ordered list of **entries**. Each entry is a contiguous commit range defined by two branch pointers:

- `<prefix>/<id>/base` — the commit *below* the range (exclusive)
- `<prefix>/<id>/head` — the tip commit of the range (inclusive)

where `prefix = gh/<github-username>` and `id` is either `local-<N>` (before submit) or the PR number `<PR#>` (after submit). The diff for entry *k* is `base..head`, which is exactly that layer's contribution — so each PR shows only its own changes.

Note that the `/base` branch is **not** the PR's base on GitHub: higher PRs target the parent entry's `/head` branch (see `submit` below), so on the remote `/base` is no longer the merge target. Its remaining job is to record the historical base each entry was last replayed from — the `old_base` anchor that `rebase --onto <expected_base> <old_base>` needs to know which commits to move. That makes it real rebase state rather than pure redundancy; it is kept (and currently still pushed) for that reason, though strictly it only needs to exist locally.

```mermaid
graph BT
    trunk["trunk (main)"]
    b0["gh/user/PR1/base<br/>(= trunk)"]
    h0["gh/user/PR1/head<br/>Gh-Stack-Id: aaaa"]
    b1["gh/user/PR2/base<br/>(= PR1 head)"]
    h1["gh/user/PR2/head<br/>Gh-Stack-Id: bbbb"]
    b2["gh/user/PR3/base<br/>(= PR2 head)"]
    h2["gh/user/PR3/head<br/>Gh-Stack-Id: cccc"]

    trunk --> b0 --> h0
    h0 -. "entry 0 diff = base..head" .- b0
    h0 --> b1 --> h1
    h1 -. "entry 1 diff" .- b1
    h1 --> b2 --> h2
    h2 -. "entry 2 diff" .- b2
```

The crucial design choice is **identity via commit trailers**. When you create an entry, the tool amends HEAD to add:

```
Gh-Stack-Id: 0bd68c35-2be0-413e-a49a-eb4e16c4298c
```

This UUID rides along through rebases (git replays trailers with the commit), so even if branch pointers get stale, the tool can always re-derive the true structure by walking commits and reading their trailers. That's what makes `doctor --fix` able to fully rebuild branches from history.

> **Two layers, read accordingly.** Everything above this point — trailers-as-identity, discover-from-refs, the cascade re-parenting model — is the *stable conceptual layer* and is worth hand-maintaining. Everything below that names specific modules, functions, and exit codes is the *volatile implementation map*: it documents the current code but will drift the moment the code is refactored, so trust the source (and its comments) over this prose when they disagree.

## Assumptions / limits

These constraints come before the implementation deep dives on purpose: they bound everything below, and several are load-bearing for base discovery and re-parenting.

A single linear stack per user prefix; first-parent-linear history within the stack range (no merge commits inside a stack); `origin/<trunk>` should be behind the first entry's base; and you shouldn't manually move commits between entries since each base/head pair moves as one block during rebase.

**Commits must be local and unpushed when first tagged.** `cmd_create` attaches the `Gh-Stack-Id` trailer by amending HEAD, which rewrites the commit SHA. That is a history rewrite: it is destructive if the commit was already pushed or shared, and it invalidates any GPG/SSH signature on the commit (re-signing is not handled). `cmd_create` enforces the precondition — it refuses if HEAD already exists on a remote-tracking branch — but signing interaction remains unsupported.

**Single writer per repo.** The discover-from-refs model assumes one mutating process at a time; two concurrent writers (e.g. an orchestrator and its subagents) could interleave amends and branch force-moves and corrupt the structure undetectably. Mutating commands (`create`, `submit`, `rebase`, `sync`, `unstack`, and `doctor --fix`) therefore take an exclusive non-blocking `flock` on `<git-dir>/gh-stack.lock`; a second concurrent invocation fails fast rather than racing. Read-only `view` and a plain `doctor` take no lock. If `flock` is unavailable the lock is skipped with a warning, and the single-writer assumption falls back to the caller.

## Implementation map (volatile)

> The module table and the function-level descriptions in this section track the code as it stands today and are expected to drift on refactor. They are kept here for orientation; the authoritative description of any function is the function itself.

The entry point is a thin dispatcher; all logic lives in sourced modules:

```mermaid
graph TD
    entry["gh-stack<br/>(resolve symlink, source libs, dispatch main)"]
    core["lib/core.sh<br/>constants, globals, output + git helpers"]
    model["lib/model.sh<br/>stack discovery, trailers, PR cache"]
    rebase["lib/rebase.sh<br/>cascade engine, conflict state"]
    branches["lib/branches.sh<br/>push/rename, PR-body rendering"]
    commands["lib/commands.sh<br/>cmd_* implementations"]

    entry --> core
    entry --> model
    entry --> rebase
    entry --> branches
    entry --> commands
    commands --> model
    commands --> rebase
    commands --> branches
    rebase --> model
    model --> core
```

| Module | Responsibility |
|--------|----------------|
| `gh-stack` | Resolves its own real path (following symlinks, since `gh extension install` symlinks the executable), sources `lib/*.sh`, and routes the subcommand in `main`. |
| `lib/core.sh` | Constants (trailer key, marker strings, rebase-state path), the PR cache globals, output helpers (`die`/`info`/`warn`), and git/repo resolution (`trunk_branch`, `trunk_ref`, `trunk_sha`, `stack_prefix`, `gen_uuid`, `require_clean_worktree`). |
| `lib/model.sh` | The stack "data layer": trailer read/write, entry discovery, the `list_entries`/`load_entry_arrays` loaders, and the PR-metadata cache. |
| `lib/rebase.sh` | The cascade-rebase engine plus conflict state save/restore. |
| `lib/branches.sh` | Branch push/rename operations and PR-body stack-section rendering. |
| `lib/commands.sh` | One `cmd_*` function per subcommand. |

The symlink resolution at the top of `gh-stack` matters: it ensures the `lib/*.sh` modules are always sourced from the repo that ships with the extension, no matter how the binary was invoked.

## The stack "data layer" (`lib/model.sh`)

Rather than store state in a config file, the tool **discovers** the stack on every invocation from git refs. The canonical reader is `list_entries`, which:

1. Enumerates all `refs/heads/<prefix>/*/head` branches via `git for-each-ref`.
2. For each, resolves the matching `/base` branch, the head/base SHAs, and the head commit's UUID trailer.
3. Computes a **sort key** = `git rev-list --count trunk..head` (commit distance from trunk), so entries naturally order bottom-to-top.
4. Emits pipe-delimited lines sorted by that key.

`load_entry_arrays` then fans those lines into six parallel Bash arrays (`ids`, `head_branches`, `base_branches`, `head_shas`, `base_shas`, `uuids`) passed by `nameref` — this is the in-memory representation every command works with.

### Base discovery and numbering

- `find_base_commit` walks `git rev-list --first-parent HEAD` to find where the new entry should start: the first ancestor that is either an existing head-branch tip or already carries a stack trailer. Failing that, `fallback_base_commit` uses the merge-base against `origin/<trunk>` (or local trunk).
- `next_local_num` scans both local and remote head/base refs to pick the next free `local-N` number, tolerating both `local-N` and bare-number (`PR#`) ids.
- `collect_tagged_commits` and `expected_base_for_tagged_commit` reconstruct the stack purely from trailers (used by `doctor`), preferring head-branch tips as authoritative for a UUID over a possibly-stale copy on the working branch.

### PR metadata cache

A key performance/offline principle: **one `gh pr list` per invocation**, never per-entry `gh pr view`. It's keyed by head-branch name and best-effort: if it fails (offline), the caches stay empty and the tool degrades to a local-only view where nothing is treated as merged. `entry_is_merged`, `entry_pr_number`, etc. are simple lookups into these maps.

The failure mode is **not binary**, and the unsafe case is the middle one. A clean empty cache (offline) is safe — nothing is treated as merged, so `rebase` leaves the stack alone. A *partial* cache is the hazard: `gh pr list` returns a capped page, so a merged PR whose head branch falls off the page makes `entry_is_merged` return false for an already-merged entry, and `rebase` re-parents its child onto a parent that has already left trunk — silently wrong, with no offline-style degrade to signal it. To shrink the window, `load_pr_cache` scopes the query to the current user (`--author "@me"`; the prefix is per-user so `submit` always authors these PRs), uses a high `--limit`, and **warns if the result count reaches the limit** so truncation surfaces instead of corrupting re-parenting quietly.

## Commands (`lib/commands.sh`)

### `gh stack` (create — the default, no subcommand)

`cmd_create` is the bare-invocation path. It refuses if HEAD already has a trailer, otherwise: finds the base commit, picks the next `local-N`, generates a UUID, **amends HEAD to attach the trailer**, and snapshots two branches (`base` at the base commit, `head` at HEAD). Critically it does **not** move your working branch — you keep committing and run `gh stack` again to add the next layer.

```mermaid
sequenceDiagram
    actor User
    participant create as cmd_create
    participant git as git

    User->>create: gh stack
    create->>git: commit_stack_id HEAD
    alt HEAD already tagged
        create-->>User: die "already head of entry"
    else
        create->>git: find_base_commit (rev-list --first-parent)
        create->>create: next_local_num, gen_uuid
        create->>git: commit --amend --trailer Gh-Stack-Id:<uuid>
        create->>git: branch <id>/base @ base_commit
        create->>git: branch <id>/head @ HEAD
        create-->>User: Created stack entry local-N
    end
```

### `gh stack submit`

The most involved command. In order:

1. `git fetch` first (so `--force-with-lease` later is evaluated against fresh remote refs), then `load_pr_cache`.
2. `push_stack_branches` pushes all non-merged base+head branches atomically with `--force-with-lease`.
3. For each entry, create a PR (or reuse an existing one). **PR targeting**: the bottom entry targets real trunk (so merging it advances the default branch); every higher entry targets its parent's `head` branch (so GitHub auto-retargets the child onto trunk when the parent merges). Either way each PR's diff is just that layer.
4. Rename branches from `local-N` to the actual PR number, both remotely (`gh api .../branches/.../rename`) and locally.
5. Re-render every PR body's stack section.

Single-commit entries use the commit subject/body as PR title/body; multi-commit entries use the head subject and an empty body.

```mermaid
sequenceDiagram
    actor User
    participant submit as cmd_submit
    participant git as git
    participant gh as gh (GitHub API)

    User->>submit: gh stack submit
    submit->>git: fetch <remote>
    submit->>gh: load_pr_cache (one gh pr list)
    submit->>git: push --atomic --force-with-lease (base+head refs)

    loop each entry (bottom → top)
        alt id is local-N
            submit->>git: title/body from commit(s)
            note over submit: base = trunk (i==0) else parent head branch
            submit->>gh: gh pr create --base --head
            gh-->>submit: PR url / number
        else already has PR
            submit->>gh: gh pr view (title/body)
        end
    end

    loop each local-N entry
        submit->>gh: rename remote base/head → PR#
        submit->>git: rename local base/head → PR#
    end

    loop each entry
        submit->>gh: gh pr edit --body (stack section)
    end
    submit-->>User: Submitted N pull request(s)
```

### `gh stack rebase` — the cascade engine (`lib/rebase.sh`)

This is the heart of keeping a stack coherent. `cascade_rebase` walks entries bottom-to-top and, for each non-merged entry, computes its **expected base** and `git rebase --onto`s it there if it's currently misaligned. `expected_base_for_index` walks *downward past merged ancestors* to the nearest unmerged parent (or trunk), using live in-loop head SHAs — so out-of-order merges re-parent correctly.

After each successful rebase, `finish_rebase_entry` uses the UUID to find the rebased copy of the commit, detaches HEAD (git won't force-update a branch that's checked out in a worktree), and force-moves the `head`/`base` branches to the new positions. Live SHAs in the loop arrays are updated so subsequent entries re-parent onto the *new* tips.

```mermaid
flowchart TD
    start([gh stack rebase]) --> fetchq{--remote given?}
    fetchq -->|yes| fetch[git fetch] --> cache
    fetchq -->|no| cache[load_pr_cache snapshot]
    cache --> action{action?}

    action -->|abort| ab[git rebase --abort<br/>restore_rebase_state] --> done([done])
    action -->|continue| cont[git rebase --continue<br/>finish current entry] --> resume[cascade from current_idx+1]
    action -->|run| clean[require_clean_worktree] --> range[compute start/end<br/>upstack/downstack/all] --> cascade

    resume --> cascade{cascade loop<br/>each entry start→end}
    cascade -->|merged| skip[skip] --> cascade
    cascade -->|aligned & unchanged| skip2[skip] --> cascade
    cascade -->|needs rebase| onto[git rebase --onto expected_base old_base]
    onto -->|conflict| save[save_rebase_state<br/>print files<br/>exit 3]
    onto -->|ok| finish[finish_rebase_entry:<br/>find UUID copy, detach,<br/>force-move head/base] --> cascade
    cascade -->|done| ret([Stack rebased])
```

**Conflict handling** uses exit code 3 and a state file (`.git/gh-stack-rebase`). On conflict, `save_rebase_state` records `start_idx`, `current_idx`, the original branch, and every entry's original SHAs. The user resolves and runs:

- `--continue` → finishes the in-progress git rebase, repoints the current entry via `finish_rebase_entry`, then resumes the cascade from the next index.
- `--abort` → `git rebase --abort` plus `restore_rebase_state`, which force-resets every branch back to its saved SHA and returns to the original branch.

`--upstack`/`--downstack` are computed by `rebase_range_for_flags`, which locates the current branch's index and clamps the `[start, end]` range. The whole operation is purely local and reads only the PR cache snapshot, so it works offline (offline = nothing merged).

### `gh stack sync`

Network-aware maintenance: fetch, fast-forward local trunk to `remote/trunk` if it's a clean ancestor (warn on divergence), `load_pr_cache`, run a full `cascade_rebase` if any entry `entry_needs_rebase`, push, then print per-entry PR state. `--prune` deletes local branches for merged PRs; `--remote` overrides the push/fetch remote.

```mermaid
flowchart TD
    start([gh stack sync]) --> clean[require_clean_worktree]
    clean --> fetch[git fetch + load_pr_cache]
    fetch --> ffq{local trunk behind<br/>remote trunk?}
    ffq -->|ancestor| ff[fast-forward trunk]
    ffq -->|diverged| warn[warn diverged]
    ffq -->|up to date| noop[no-op]
    ff --> needsq
    warn --> needsq
    noop --> needsq
    needsq{any entry<br/>needs rebase?} -->|yes| cascade[cascade_rebase 0 -1]
    needsq -->|no| push
    cascade --> push[push_stack_branches]
    push --> report[report per-entry PR state]
    report --> pruneq{--prune & merged?}
    pruneq -->|yes| prune[delete local merged branches]
    pruneq -->|no| done([Stack synced])
    prune --> done
```

### `gh stack view [--json]`

Read-only status. Loads entries + PR cache and prints either a human view (icons, PR numbers, current-entry marker `←`, "needs rebase" warnings) or a single JSON object (`trunk`, `prefix`, `currentBranch`, `branches[]` with per-entry `isCurrent`/`isMerged`/`needsRebase`/`pr`) intended for agent/tooling consumption. JSON strings go through `json_escape`.

### `gh stack doctor [--fix]`

The integrity checker and the reason the trailer design exists. It cross-references three sources — head branches, tagged commits reachable from HEAD (`collect_tagged_commits`), and computed expected bases — and reports: duplicate UUIDs, missing base branches, untracked tagged commits (a trailer with no branch), stale head branches, misaligned bases, orphaned head branches, missing trailers, and **merge commits inside the stack range** (which silently break the `--first-parent` base discovery the whole model relies on — reported, not auto-repaired). With `--fix` it repairs each repairable case: recreating missing branches, repointing stale/misaligned ones, and minting fresh `local-N` names for tagged commits that lost their branches. Because `--fix` mutates based on the same ordering heuristics it is checking, `--fix --dry-run` prints the exact create/repoint plan without touching any ref, so the repair can be eyeballed before it runs. It's also the recovery path for an interrupted `submit`. Exit code 1 if issues remain unfixed.

```mermaid
flowchart TD
    start([gh stack doctor]) --> scan1[scan head branches:<br/>record SHA, UUID, base presence]
    scan1 --> scan2[collect_tagged_commits:<br/>UUIDs reachable from HEAD]
    scan2 --> checks{per tagged commit}
    checks --> c1[no head branch?<br/>→ untracked]
    checks --> c2[head SHA != tag?<br/>→ stale]
    checks --> c3[base != expected?<br/>→ misaligned]
    checks --> c4[no trailer on tip?<br/>→ warn]
    scan1 --> c5[orphaned head branch?<br/>duplicate UUID?]
    c1 --> fixq
    c2 --> fixq
    c3 --> fixq
    c4 --> fixq
    c5 --> fixq{--fix?}
    fixq -->|yes| repair[recreate / repoint branches<br/>mint local-N for orphan tags] --> rerun([re-run doctor])
    fixq -->|no| issuesq{issues > 0?}
    issuesq -->|yes| exit1([exit 1]) 
    issuesq -->|no| healthy([Stack is healthy])
```

### `gh stack unstack [--local]`

Tears down the bookkeeping: deletes all base/head branches locally (and remotely unless `--local`). Commits and their `Gh-Stack-Id` trailers are preserved, and open PRs are **not** closed — it just removes the stack scaffolding.

## Branch operations & PR bodies (`lib/branches.sh`)

- `push_stack_branches` builds a ref list of non-merged base+head branches and pushes them in one `git push --atomic --force-with-lease`.
- `rename_remote_branch`/`rename_local_branch` handle the `local-N` → `PR#` transition (remote rename via the GitHub API with URL-encoded slashes).
- `build_stack_section` + `append_stack_to_body` render a stack list into each PR body. It's delimited by an invisible HTML marker (`<!-- gh-stack -->`) so it never collides with your own content and can be idempotently replaced. Merged entries get a checkmark, open ones an open box, and the current PR a trailing `←`.

## End-to-end lifecycle

```mermaid
stateDiagram-v2
    [*] --> Committing
    Committing --> LocalEntry: gh stack (amend + tag + branches)
    LocalEntry --> Committing: keep committing / gh stack again
    LocalEntry --> Submitted: gh stack submit (push, open PRs, rename → PR#)
    Submitted --> Submitted: gh stack sync (fetch, rebase, push)
    Submitted --> Rebased: gh stack rebase (re-parent onto updated parents)
    Rebased --> Submitted: gh stack submit / sync
    Submitted --> Merged: PRs merge on GitHub
    Merged --> Submitted: gh stack rebase (skip merged, re-parent children)
    Submitted --> [*]: gh stack unstack (branches removed)
    LocalEntry --> [*]: gh stack unstack
```

## Cross-cutting design principles

- **State lives in git, not config.** Branches + trailers are the source of truth; everything is rediscovered each run, which is what makes `doctor` possible.
- **Trailers are the durable identity.** Branch pointers are disposable caches over the trailer-defined structure.
- **One PR-list query for reads.** `load_pr_cache` is the only PR query a command makes, never per-entry `gh pr view`. This applies to the *read* of PR state; it does not mean a command makes a single network call. `submit` in particular is inherently N calls and **not atomic** — per entry it creates a PR, renames both branches remotely, and edits the body — so a partial failure leaves a half-submitted stack. Its reconciliation path is `doctor --fix` (and re-running `submit` is safe).
- **Offline-safe and deterministic.** `rebase` never calls `gh` directly — it reads only the cache snapshot, so it behaves identically offline (treating nothing as merged).
- **Worktree safety.** Mutating commands require a clean tree; the engine detaches HEAD before force-moving checked-out branches, and uses `--force-with-lease`/`--atomic` for pushes.
- **Recoverability.** Interrupted `submit` and conflicted `rebase` both have explicit reconciliation paths (`doctor --fix`, `rebase --continue/--abort` with a state file).

### Design fork: the `local-N → PR#` rename

There is an unresolved tension between "**Trailers are the durable identity / branch pointers are disposable caches**" and the fact that the branch *name* still encodes the PR number. If the name is a disposable cache, it does not need to match the PR at all. The entire rename apparatus exists only to make that cache's name match the PR:

- the GitHub branch-rename API call (`rename_remote_branch`),
- the local `git branch -m` (`rename_local_branch`),
- the dual `local-N` / bare-`PR#` parsing threaded through `next_local_num` and `extract_entry_id`,
- and a whole class of submit failure — the remote rename is the most API-fragile step in `submit`, reconciled only by `doctor --fix`.

**The alternative** is to name head branches `gh/<user>/<uuid-prefix>/head` permanently, never rename, and keep the PR-number association where it already lives (the PR cache and the rendered PR body). The cost is purely cosmetic: remote branch names read as opaque UUIDs instead of `.../1234/head`, which is uglier for humans browsing branches on GitHub.

**Current choice:** we keep the rename, accepting the extra API surface and failure mode, in exchange for human-readable `.../<PR#>/head` branch names on the remote. This is a deliberate fork, not an invariant — if the rename's fragility outweighs the readability, switching to permanent UUID names is a localized change (`submit` stops renaming; `next_local_num`/`extract_entry_id` stop parsing `PR#`).
