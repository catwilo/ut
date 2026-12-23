# ut

Repo manager for the unix-toolkit-tools ecosystem (Termux, Debian, macOS).

`ut` does ONE thing: manage git repositories registered in `repos.tsv`.
It does NOT manage tasks (that is `miko`) and does NOT manage websites
(that is `ksite`). Each tool owns its domain; they share only the repo
name as a key.

Source of truth for the repo registry: `repos.tsv`.
Source of truth for git state: `git` itself. `ut` never duplicates it.

## Installation

    git clone git@github.com:catwilo/ut.git ~/unix-toolkit-tools/ut
    sh ~/unix-toolkit-tools/ut/install.sh

`install.sh` symlinks `ut` into PATH, installs the git pre-commit hook
template globally (`init.templateDir`), and populates the hook in every
already-cloned repo. It also ensures `gh` and `jq` are installed for GraphQL
lock summaries, using the system package manager when either is missing.
Idempotent.

## Usage

    ut <command> [args]

Run `ut` without args, or `ut -h` / `ut --help`, for the canonical
command list with descriptions. This README documents the intent and the
conventions; `--help` is the reference for exact flags and arguments.

### Read (all repos)

    ut list                    list all registered repos
    ut list <tag>              filter by tag
    ut list local              cloned repos (any path: $DST or custom)
    ut list cloud              only repos that exist on GitHub
    ut list shared             repos on GitHub shared with the user (collaborator)
    ut list orphans            local clones not in repos.tsv
    ut status [--refresh] [repo|--all]  local snapshot incl. stashes (no network)
    ut status --refresh [repo|--all]    fetch origins and compare active nodes
    ut diff                    uncommitted changes across all repos
    ut fetch                   fetch all remotes

### Git (all repos)

    ut sync [tag]              update ut itself, sync repos (scoped recommended)
    ut push                    push repos ahead of their remote
    ut run '<cmd>' [repo|tag|--all]  run a shell command in the selected scope

Note: `ut sync` without tag touches EVERY repo. In daily work prefer
scoped sync via `miko sync <repo>` for tasks, and `ut ship <repo>`
for code. Global sync is for explicit manual use.

### Git (one repo)
    ut clone                   clone all registered repos
    ut clone <tag>             clone only repos with that tag
    ut clone <owner/repo>...   clone any GitHub repo (own, shared, public)
                               auto-registers on success
    ut branch <repo> <branch>  pull+rebase, create branch (autostash)
    ut ship <repo>             rebase+merge+push, delete branch

### Shared repo locks

    ut lock                           list locked repos across the registry
    ut lock <repo> [reason]           reserve a repo for this node
    ut lock --status <repo>           show owner node alias, UTC date, reason and lock ID
    ut unlock <repo>                  release this node's reservation
    ut unlock <repo> --force <lock-id> recover an abandoned reservation explicitly

The list includes registered repos without a local clone and reports
an incomplete result if an origin cannot be checked. It uses one GitHub
GraphQL request to read lock metadata. If GraphQL is unavailable (for example,
`gh` is unauthenticated), it warns and falls back to a live Git scan. Each
locked repo shows the current owner alias and reservation reason. Use
`--status <repo>` for the UTC date and lock ID.

Before investigating a suspected failure or starting a fix, run for example
`ut lock clipso 'investigate Alt+G'`, then use the normal branch/commit/ship
flow. The owner can continue working and distribute while keeping the
reservation. Unlock only after distribution succeeds on every target node.
If distribution fails, inspect where it stopped; ask twice for explicit
confirmation before any manual unlock. Ship does not release automatically.
Locks are explicit: branch does not acquire one for you.

The authority is the reserved annotated tag `refs/tags/ut-work-lock` on
`origin`, not a synced local file. It records the stable node ID, UTC date,
reason and a nonce. Acquisition and release use Git compare-and-swap: two
nodes cannot acquire the same reservation, and recovery cannot delete a
newer lock. Locks persist until explicitly released; there is no timeout.
Use the current lock ID from `--status` for an intentional forced recovery
when the original node is unavailable.

Modifying `ut` invocations check their entire scope before starting.
Other nodes are blocked from branch, commit, ship, sync, push, run, removal,
rename and registry edits for a locked repo. Sync/push also check ut itself;
registry edits check the registry repo. `ut new` and `ut clone` are
lock-free: they add or read repository rows, and `_tsv_publish` rebases and
merges distinct rows by repository name when concurrent pushes race. Different
edits to the same row stop for manual repair. The lock owner may distribute
without releasing the reservation. Each remote worker verifies that the lock
ID still matches before pulling or installing; other nodes cannot distribute a
locked repo. An unlocked repo with a new lock appearing mid-distribution fails
closed. An unreachable origin stops guarded writes. Local reads (`status`,
`diff`, `path`, `info`, `fetch`) remain available. Existing-clone checks in
`clone` are read-only; new clones can be read, but subsequent modifying
commands are guarded. Local-only repos without an origin cannot use shared
locks.

All participating nodes must run this ut version. The lock guards ut
commands; it cannot stop an editor, direct Git commands, older ut versions,
or operations already running when the lock was acquired. This is a
coordination safeguard, not a filesystem permission mechanism. Lock before
starting work, and keep the reserved tag out of manual tag maintenance.

### Registry (automatic)

    ut reconcile               adopt local clones missing from repos.tsv
    ut untrack <repo>          publish registry removal; keep local clone and GitHub repo
    ut unclone <repo>          move local clone to trash only
    ut tag <repo> +<tag>|-<tag> add/remove a tag
    ut pause <repo>            mark as paused
    ut resume <repo>           mark as active
    ut archive <repo>          mark as archived
    ut info <repo>             show metadata + git state
    ut path <repo>             print resolved on-disk path (for scripts)

    ut new <repo> <tags> '<desc>'      create + clone + distribute to nodes
    ut new ... --at <dir>              clone under <dir>/<repo> instead of $DST
                                       (custom path stored in repos.tsv col 6)
    ut delete <repo>                   delete on GitHub + untrack + trash
    ut rename <old> <new>              rename on GitHub + propagate to nodes

### Custom paths (repos.tsv column 6)

Every repos.tsv row has an optional 6th column for a path.
Empty means the standard location (`$DST/<repo>`, i.e.
`~/unix-toolkit-tools/<repo>`). An absolute path is used when it exists
on the current node; otherwise UT falls back to the standard location.
A `~/...` path expands under each node's home and remains the clone
destination even before it exists. Custom paths are honored by `path`,
`list local`, `install`, `info`, `branch`, `ship`, `distribute`,
`unclone`, and `rename`.

No other command may hardcode `$DST/$repo`. All path resolution goes
through the `repo_dir` helper (lib-ut/query.sh).

### Nodes (multi-machine)

    ut machines                ping all nodes
    ut machines diff           per-repo git state across nodes
    ut distribute <repo>       verify one published revision on all active remote nodes
    ut distribute --install <repo>  verify all checkouts, then run install.sh local and remote

Distribute only after shipping the repo: ut refuses while any local branch besides
main remains. Local main must match the published origin/main. Each target
node uses the registered sync-core checkout (core tag) to fast-forward a
clean main and verify the published commit before installation. Modified,
ahead, or diverged checkouts fail without rebasing. Local installation
also requires a clean checkout of the published main.

#### distribute display modes

Ut delegates the transport to `nya`. The display mode is chosen by nya's
auto-detection (or forced with `--panes` / `--mix` / `--quiet`, which ut
forwards verbatim). See `nya --help` for the modes:

    panes     tmux window, un panel por nodo (live output)
    mix       prefijo [alias] por linea
    grouped   agrupa nodos con salida identica
    quiet     solo resumen; logs a disco
    json      salida estructurada (no la usa ut)

Nya's auto-detection:

    clipso sin tmux  -> mix
    dentro de tmux   -> panes
    TTY sin tmux     -> mix
    sin TTY          -> grouped

## Standard fix flow

    1. ut branch <repo> <type>/<name>
    2. edit files
    3. verify locally
    4. ut ship <repo>              rebase+merge+push to main, delete branch
    5. [optional] ut distribute --install <repo>   pull + install on nodes
    6. miko sync <repo>         reconcile task state (scoped)

Steps 5 and 6 are asked explicitly; never run them autonomously.

## repos.tsv

Tab-separated: `name / tags / description / state`. Edit via
`ut reconcile`, `ut tag`, `ut untrack`, `ut pause|resume|archive`. Never
hand-edit unless recovering from an error.

## Tag vocabulary

    tool    CLI tool, daily use
    cli     command-line interface
    cfg     dotfiles / configuration
    util    small utility, no installer
    infra   infrastructure / provisioning
    net     networking
    sec     security / audit
    svc     background service
    core    foundational dependency
    client  client project (external)
    web     web frontend
    app     application (gui, mobile)
    audio   audio synthesis / processing
    docs    documentation
    arc     archived / reference only
    game    game or emulation
    fw      firmware / kernel driver
    bot     automation bot
    project multi-purpose project
    personal personal projects

## Integration

- `miko` owns tasks. `ut` does not know about tasks.
- `ksite` owns websites. `ut` does not know about Netlify/Cloudflare.
- `nina` provides node aliases. `ut machines` uses them via nya.
- `gh` is required for GitHub operations (create, delete, rename).

## Documentation

- `ARCHITECTURE.md` -- module layout, flow, invariants.
- `DECISIONS.md` -- why things are the way they are (ADR-lite).
- `PORTFOLIO.md` -- project index by tag.
- `err.md` -- known failure modes and recovery.

## Tests

    bash tests/run.sh

Lock regression tests use isolated clones and a bare local remote; no live
repo, clipboard or remote node is modified.

## Output

The custom terminal palette uses sage for commands/success, amber for
warnings/locks, coral for errors, blue for information and lavender for
section headings. Descriptions use a neutral gray; the daily command block
has an amber heading. Terminals with 256 colors receive these muted accents;
other terminals use standard ANSI colors.

Help starts with context, scope and the work flow, then the reference.
The most-used commands are grouped at the very end. Lock reports separate
the repo, owner, UTC date, reason and recovery ID; internal nonces are omitted.
Labels remain readable without color.

Colors appear only on terminal streams. Set `NO_COLOR=1` to disable them;
pipes, redirected logs and `TERM=dumb` receive plain text. Child tools
retain their existing plain-output configuration. The installer uses the
same palette.
