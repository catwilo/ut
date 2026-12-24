# Architecture -- ut

Repo manager for unix-toolkit-tools. Single entrypoint `ut` sources
`lib-ut/*.sh` modules and dispatches to `cmd_*` functions.

## Scope

`ut` manages git repositories. It does NOT manage tasks (`miko`) and
does NOT manage websites (`ksite`). A repo registered in `ut` may or may
not have a miko bucket; a miko project may or may not have a repo. The
two systems are independent and share only the name.

## Files

| File | Responsibility |
|---|---|
| `ut` | Entrypoint. Parse command, source libs, dispatch. ~145 lines. |
| `repos.tsv` | Registry. TSV: name, tags, description, state, owner, path. Source of truth. Column 6 (path) is optional; empty means standard location. |
| `lib-ut/output.sh` | Shared messages, palette, and owner-tool colors for repo listings. |
| `lib-ut/*.sh` | Command implementations, one concern per file. |
| `ut-collect.sh` | POSIX collector. Emits per-repo git state for `ut machines diff`. |
| `install.sh` | Symlinks `ut` into PATH; populates git hooks in all repos. |
| `git-templates/hooks/pre-commit` | Blocks direct commits on main/master. |
| `templates/` | `biome.json` + `client-web-standard.md` for new projects. |

## lib-ut/ modules

| File | Responsibility |
|---|---|
| `changelog.sh` | `log_change()`. Appends distribute/install events. |
| `query.sh` | Repo listing/filtering by tag or name (`repos_for_target()`). **`repo_dir()`** is the single source of truth for resolving a repo's on-disk path; **`cmd_path()`** exposes it as `ut path <repo>` for scripts and remote distribute. |
| `status.sh` | `cmd_status()`. Local read-only snapshot by default; `--refresh` fetches origins and compares active nodes. |
| `sync.sh` | `cmd_sync()`. Pulls all repos, self-updates ut. |
| `registry.sh` | `cmd_reconcile/untrack/unclone/tag/pause/resume/archive/info`. Edits repos.tsv; auto-registers clones. |
| `admin.sh` | `cmd_new/create/delete/rename`. Destructive GitHub operations. Also `_tsv_publish()`. |
| `nodes.sh` | `cmd_machines`. Node listing and machine-state reads via nina + nya. |
| `distribute.sh` | `cmd_distribute`. Delegates the per-repo transport to `nya run`. Ut keeps the policy (what "install" means, which repo, path resolution); nya owns the fan-out. |
| `lock.sh` | Explicit remote node reservations, Nina alias metadata, compare-and-swap acquire/release and mutation preflight. |
| `identity.sh` | Reads the local node ID and alias from `nina status --with-id`. |

## Entrypoint flow

1. Resolve `$TSV` (from `$UT_HOME` or fallback to repo-local `repos.tsv`).
2. Source every module in `lib-ut/` (order matters: `changelog` first
   because others call `log_change()`).
3. Preflight guarded mutations against live origin locks; reads, `new` and
   `clone` skip this. Registry additions reconcile concurrent rows on push.
4. Dispatch `$CMD` to the matching `cmd_*` function.

## Standard flow

1. `ut branch <repo> <branch>` -- pull+rebase, create branch (autostash).
2. Edit files.
3. Verify (local check, visual if UI).
4. `ut ship <repo>` -- rebase+merge+push to main, delete branch.
5. `ut distribute [--install] <repo>` -- pull to all nodes; --install runs install.sh local + remote.
6. `miko sync <repo>` -- reconcile task state, scoped.

## Invariants

- **`main` is always the merge target.** `ut ship` rebases onto
  `origin/main` when needed, preserving existing merge history when the branch
  already includes origin/main. It fast-forwards main, pushes, deletes the source branch. No
  other branch is ever a merge target for ship.
- **Distribute only after shipping.** Before any local install or remote fan-out,
  ut checks branch refs through sync-core and refuses while a branch besides main remains locally or on origin.
- **The pre-commit hook blocks direct commits on main/master.** Only
  `--no-verify` with a documented reason (ut's own registry self-update,
  first-ever commit on a fresh repo) bypasses it. See DECISIONS.
- **`repos.tsv` changes propagate to nodes.** `ut clone` (auto-register),
  `ut reconcile`, `ut delete`, `ut rename` and `ut new` call `_tsv_publish`.
  A rejected non-fast-forward push is rebased and retried; distinct repo rows
  merge by name, while conflicting edits to the same row stop for manual repair.
- **No task or website knowledge in ut.** No files under `ut/` should
  reference miko buckets, Netlify tokens, or Cloudflare tunnels.
- **Destructive ops are explicit.** `ut delete` (GitHub), `ut unclone`
  (local, recoverable via maid), `ut untrack` (published registry removal) are three
  distinct scopes -- never confuse them.
- **Symlink install, never copy.** `install.sh` symlinks `ut` from the
  repo into PATH. Deleting the repo breaks the install by design (the
  repo is the source of truth).
- **All repo path resolution goes through `repo_dir`.** No file under
  `lib-ut/` may hardcode `$DST/$repo` (except `query.sh` itself, where
  the fallback lives). The repo lives at `$DST/<repo>` when col 6 is
  empty or points to a missing absolute path. A `~/...` path in col 6
  resolves under the current node's home, even before clone. Commands that touch the
  filesystem -- `info`, `list local`, `install`, `branch`, `ship`,
  `distribute`, `unclone`, `rename` -- all call `repo_dir`. New commands
  must do the same; a grep for `$DST/` outside `query.sh` should return
  nothing.
- **Remote distribute resolves the path dynamically.** `_remote_repo_path`
  asks each remote to print `ut path <repo>` and checks that the result
  actually contains a `.git` before treating it as cloned. If it does
   not, the remote falls back to `ut clone <owner/repo>`, which honors the
  same column 6. Custom paths therefore work across nodes without any
  hardcoded knowledge on the origin side.

## Status report

`ut status [repo|--all]` is a local, read-only snapshot. It uses existing
remote-tracking refs and never pulls registries, syncs miko tasks, calls
GitHub, fetches repos, or opens SSH sessions. The report groups repositories
with issues, healthy repositories, and missing local clones. Its final summary
lists every repository that is not OK; missing clones are explicitly marked as
not inspected.

A stash counts as an issue even when the working tree is clean. The issue
flags include `stash:N`, and the detailed report prints `git stash list` so
the saved entries remain visible during handoff.

Use `ut status --refresh [repo|--all]` when live data is needed. It fetches
only cloned repos with an `origin`, fetching in batches of up to eight workers
and collecting remote snapshots across up to eight repositories concurrently,
replaying all diagnostics in repository order. It checks GitHub only when authenticated,
and compares only nodes Nina currently marks active. `--remote` remains an
alias for `--refresh`. It does not update `repos.tsv` or `.tasks`; those
have their own explicit sync commands.

## Multi-node distribution

`ut distribute <repo> [--install] [--mix|--quiet|--panes]` updates the
repo on every reachable remote node. Ut retains the policy; **nya owns
the transport**.

Flow:

1. Ut pins origin/main through sync-core, fast-forwards a clean local main if
   needed, and reads one `nina status --with-id` snapshot for the lock owner
   check, local alias, and remote targets. Both phases reuse that inventory.
2. Every remote worker verifies the lock and settles a clean checkout on
   that exact revision through sync-core. Ut rechecks origin and local HEAD.
3. Optional installation runs only after the code delivery passes, first
   locally and then on the same remote inventory. Workers recheck the
   revision and lock before installing.
4. Ut checks origin and the local checkout again and records success.

What lives in nya (see its own ARCHITECTURE.md): parallel fan-out,
warm-up of SSH multiplex, per-worker `.log` + `.rc` protocol, Ctrl-C in
two phases, display modes (`panes` / `mix` / `grouped` / `quiet` /
`json`), retry policy, log retention.

There is no `ut distribute all`. For multiple repos, name each one:

    ut distribute <repo1> && ut distribute <repo2>

An implicit fan-out to N repos multiplies the blast radius without
notice and cannot be reviewed without flooding the terminal.

## Hook population

`install.sh` sets `git config --global init.templateDir` to
`git-templates/`, then iterates every existing clone in
`~/unix-toolkit-tools/*` and copies the hook into `.git/hooks/` if
missing. Repos cloned before the install get the hook on next run.

## err.md

See `err.md` for known failure modes: registry drift, node
unreachable, hook not installed, `_tsv_publish` push failure.

## Shared repo reservation

`lock.sh` stores the reservation as an annotated tag at
`refs/tags/ut-work-lock` in each repo's origin. Tag objects are created with
`mktag` pointing to an empty, parentless metadata commit. No development
commit is published, and no local tag, working tree or index is changed. Creation
requires an absent remote ref; deletion requires its exact current object
ID (`--force-with-lease`). No cached tracking ref decides ownership.

Detailed lock reports resolve the current owner alias from the local Nina
registry, then fall back to the alias recorded at acquisition. The no-argument
list uses the alias recorded at acquisition and never starts Nina. Legacy locks
without an alias show `unknown node` with the stored owner ID. The internal node
ID is used for ownership checks.

The no-argument `ut lock` first reads the reserved ref and annotated tag
message for the registry in one GitHub GraphQL request. It never starts Nina.
If GraphQL is unavailable or returns incomplete metadata, it warns and falls
back to checking refs in parallel with Git, including repos without a local
clone. The fallback fetches tag objects without updating refs or FETCH_HEAD;
for repos without a clone, objects are stored in
`$XDG_CACHE_HOME/ut/lock-objects.git` (or `~/.cache` when unset). Unreachable
origins are reported and make the list incomplete.

Mutation preflight checks all targets before self-update, autostash or
fan-out. The owner may work and distribute under its reservation. Remote
workers accept that distribution only while the remote lock ID still matches
the owner's observed ID; without an owner reservation, any lock blocks pull
and install. Reads stay local except explicit
lock status. Missing authority or invalid metadata fails closed. An origin
that is not configured denotes a local-only repo. Explicit unlock, not ship
or a timer, ends the reservation. Older clients and raw Git/editor activity
are outside this cooperative guard.
