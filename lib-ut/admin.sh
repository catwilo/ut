#!/usr/bin/env bash
# lib-ut/admin.sh -- destructive GitHub operations: create, new, delete, rename
# sourced by ./ut; expects $TSV, $DST, $GITHUB_USER set by the entrypoint
# WARNING: every command here mutates GitHub directly (create/delete/rename repos)

# _tsv_publish <msg> -- commit and push repos.tsv so a registry change
# reaches every node. Without this, a create/rename/delete/untrack stays local and
# other nodes cannot resolve the repo (remote clone fallback fails there).
_tsv_merge_unmerged() {
    _m_dir=$1
    python3 - "$_m_dir" <<'PYEOF'
import subprocess
import sys
from pathlib import Path

repo = sys.argv[1]

def read_stage(stage):
    raw = subprocess.check_output(
        ["git", "-C", repo, "show", f":{stage}:repos.tsv"]
    ).decode("utf-8")
    lines = raw.splitlines()
    if not lines:
        raise SystemExit("repos.tsv stage is empty")
    header = lines[0]
    rows = {}
    for line in lines[1:]:
        if not line:
            continue
        fields = line.split("\t")
        if fields[0] in rows:
            raise SystemExit(f"duplicate registry row: {fields[0]}")
        rows[fields[0]] = line
    return header, rows

header, base = read_stage(1)
_, ours = read_stage(2)
_, theirs = read_stage(3)
merged = []
order = list(ours)
order.extend(name for name in theirs if name not in ours)
for name in order:
    before = base.get(name)
    local = ours.get(name)
    remote = theirs.get(name)
    if local == remote:
        chosen = local
    elif local == before:
        chosen = remote
    elif remote == before:
        chosen = local
    else:
        raise SystemExit(
            f"concurrent edits conflict for repo {name}; resolve manually"
        )
    if chosen is not None:
        merged.append(chosen)

Path(repo, "repos.tsv").write_text(header + "\n" + "".join(row + "\n" for row in merged))
PYEOF
}

_tsv_abort_registry_rebase() {
    _ta_dir=$1
    _ta_git_dir=$(git -C "$_ta_dir" rev-parse --absolute-git-dir) || return 1
    if [ -d "$_ta_git_dir/rebase-merge" ] || [ -d "$_ta_git_dir/rebase-apply" ]; then
        git -C "$_ta_dir" rebase --abort
    fi
}

_tsv_registry_rebase() {
    _tr_dir=$1
    if git -C "$_tr_dir" pull --rebase origin main; then
        return 0
    fi

    _tr_conflicts=$(git -C "$_tr_dir" diff --name-only --diff-filter=U)
    if [ "$_tr_conflicts" != "repos.tsv" ]; then
        _tsv_abort_registry_rebase "$_tr_dir"
        return 1
    fi

    if ! _tsv_merge_unmerged "$_tr_dir"; then
        _tsv_abort_registry_rebase "$_tr_dir"
        return 1
    fi
    git -C "$_tr_dir" add repos.tsv || {
        _tsv_abort_registry_rebase "$_tr_dir"
        return 1
    }
    GIT_EDITOR=true git -C "$_tr_dir" rebase --continue
}

_tsv_publish() {
    _p_msg="$1"
    _p_dir="$(dirname "$TSV")"
    [ -d "$_p_dir/.git" ] || return 0
    info "cmd: git -C \"$_p_dir\" add repos.tsv && commit && push origin main"
    # --no-verify: programmatic commit of a single registry update on main.
    if ! git -C "$_p_dir" add repos.tsv \
        || ! git -C "$_p_dir" commit --no-verify -m "chore(ut): $_p_msg"; then
        err "repos.tsv commit failed"
        return 1
    fi
    if ! git -C "$_p_dir" push origin main; then
        warn "registry push raced with another update; rebasing and retrying"
        if ! _tsv_registry_rebase "$_p_dir"; then
            err "repos.tsv could not be rebased onto origin/main"
            return 1
        fi
        if ! git -C "$_p_dir" push origin main; then
            err "repos.tsv retry push failed"
            return 1
        fi
    fi
    ok "repos.tsv pushed to origin"
    _tsv_reload
}

cmd_new() {
    _at=""
    # Parse --at <path> anywhere in the args.
    _args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --at)
                shift
                _at="${1:-}"
                [ -z "$_at" ] && die "ut new: --at requires a path"
                shift
                ;;
            *)  _args+=("$1"); shift ;;
        esac
    done
    set -- "${_args[@]+"${_args[@]}"}"
    _repo="${1:-}"; _tags="${2:-}"; _desc="${3:-}"
    [ -z "$_repo" ] || [ -z "$_tags" ] || [ -z "$_desc" ] && die "usage: ut new <repo> <tags> \"<description>\" [--at <path>]"
    grep -q "^$_repo	" "$TSV" && die "$_repo already in repos.tsv"
    gh auth status >/dev/null 2>&1 || die "gh not authenticated -- run: gh auth login"
    info "cmd: gh repo create \"$GITHUB_USER/$_repo\" --private --description \"$_desc\""
    info "creating GitHub repo $GITHUB_USER/$_repo..."
    gh repo create "$GITHUB_USER/$_repo" --private --description "$_desc" || die "gh repo create failed"
    # Store the FINAL clone path (not the parent passed to --at) so
    # repo_dir can resolve it directly without guessing.
    _stored_path=""
    if [ -n "$_at" ]; then
        # Resolve to an absolute path when possible, fall back to as-given.
        _stored_path="${_at%/}/$_repo"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_repo" "$_tags" "$_desc" "active" "$GITHUB_USER" "$_stored_path" >> "$TSV"
    ok "registered: $_repo in repos.tsv"
    _tsv_publish "register $_repo"
    _clone_root="${_at:-$DST}"
    mkdir -p "$_clone_root"
    _url="$(repo_url "$_repo")"
    if ! git clone "$_url" "$_clone_root/$_repo"; then
        err "$_repo  clone failed"
        return 1
    fi
    ok "$_repo cloned to $_clone_root/$_repo"
    printf '# %s\n\n%s\n' "$_repo" "$_desc" > "$_clone_root/$_repo/README.md"
    printf '*.new\n*.bak\n' > "$_clone_root/$_repo/.gitignore"
    git -C "$_clone_root/$_repo" add README.md .gitignore
    # --no-verify: this is the repo's first-ever commit, on main, before any
    # branch exists to receive the pre-commit hook -- the global hook blocks
    # direct commits on main/master, which would leave every new repo stuck
    # with README staged but uncommitted (see ut#11). This is the one
    # legitimate, intentional bypass the hook policy itself allows.
    git -C "$_clone_root/$_repo" commit --no-verify -m "docs: add README"
    git -C "$_clone_root/$_repo" push -u origin main || git -C "$_clone_root/$_repo" push -u origin master || warn "push failed -- run manually"
    ok "initial commit pushed"

    # Fan-out delegado a nya @all: nya ya paraleliza por nodo y reporta
    # exito/fallo por worker. Reimplementar el loop aca seria duplicar el
    # orquestador y serializar lo que ya es paralelo.
    _url="$(repo_url "$_repo")"
    info "syncing $_repo -> all nodes..."
    if nya @all "git -C ~/unix-toolkit-tools/ut pull --rebase origin main >/dev/null 2>&1; mkdir -p ~/unix-toolkit-tools && [ -d ~/unix-toolkit-tools/$_repo/.git ] || git clone $_url ~/unix-toolkit-tools/$_repo"; then
        ok "$_repo distributed to all nodes"
    else
        warn "$_repo distributed with errors -- see worker output above"
    fi
}

cmd_delete() {
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut delete <repo>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found in repos.tsv"
    info "cmd: gh repo delete \"$GITHUB_USER/$_repo\" --yes"
    info "deleting GitHub repo $GITHUB_USER/$_repo..."
    gh repo delete "$GITHUB_USER/$_repo" --yes || die "gh repo delete failed"
    python3 - "$TSV" "$_repo" << 'PYEOF'
import sys
tsv, repo = sys.argv[1], sys.argv[2]
lines = [l for l in open(tsv).readlines() if not l.startswith(repo + "\t")]
open(tsv, "w").writelines(lines)
print(f"ok: {repo} removed from repos.tsv")
PYEOF
    if [ -d "$(repo_dir "$_repo")" ]; then
        if maid trash "$(repo_dir "$_repo")"; then
            ok "local clone moved to trash"
        else
            warn "maid trash failed — remove $(repo_dir "$_repo") manually"
        fi
    fi
    _tsv_publish "delete $_repo"
}

cmd_rename() {
    _old="${1:-}"; _new="${2:-}"
    [ -z "$_old" ] || [ -z "$_new" ] && die "usage: ut rename <old> <new>"
    grep -q "^$_old	" "$TSV" || die "$_old not found in repos.tsv"
    gh auth status >/dev/null 2>&1 || die "gh not authenticated — run: gh auth login"
    info "cmd: gh repo rename \"$_new\" --repo \"$GITHUB_USER/$_old\" --yes"
    info "renaming GitHub repo $_old -> $_new..."
    gh repo rename "$_new" --repo "$GITHUB_USER/$_old" --yes || die "gh repo rename failed"

    python3 - "$TSV" "$_old" "$_new" << 'PYEOF'
import sys
tsv, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(tsv).readlines()
out = []
for l in lines:
    p = l.rstrip("\n").split("\t")
    if p[0] == old:
        p[0] = new
        out.append("\t".join(p) + "\n")
    else:
        out.append(l)
open(tsv, "w").writelines(out)
print(f"ok: {old} -> {new} in repos.tsv")
PYEOF

    _old_path="$(repo_dir "$_old")"
    if [ -d "$_old_path" ]; then
        _new_path="$(dirname "$_old_path")/$_new"
        if mv "$_old_path" "$_new_path"; then
            ok "local clone moved: $_old_path -> $_new_path"
        else
            warn "mv failed — move manually"
        fi
        # Update column 6 to the new path so future repo_dir lookups work.
        python3 - "$TSV" "$_new" "$_new_path" << 'RPYEOF'
import sys
tsv, new, new_path = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(tsv).readlines()
out = []
for l in lines:
    p = l.rstrip("\n").split("\t")
    if p[0] == new:
        while len(p) < 6:
            p.append("")
        p[5] = new_path
        out.append("\t".join(p) + "\n")
    else:
        out.append(l)
open(tsv, "w").writelines(out)
RPYEOF
        _url="$(repo_url "$_new")"
        if git -C "$_new_path" remote set-url origin "$_url"; then
            ok "remote URL updated"
        else
            warn "remote URL update failed"
        fi
    fi

    _tsv_publish "rename $_old -> $_new"
    _rename_propagate "$_old" "$_new"
}

# _rename_propagate <old> <new> -- update every other node: pull ut (so its
# repos.tsv carries the new name), rename its local clone, fix its remote.
_rename_propagate() {
    _rp_old="$1" _rp_new="$2"
    # Mismo criterio que cmd_new: fan-out via nya @all, que ya es
    # paralelo y reporta exito/fallo por worker.
    _url="$(repo_url "$_rp_new")"
    info "propagating rename to all nodes..."
    if nya @all "git -C ~/unix-toolkit-tools/ut pull --rebase origin main >/dev/null 2>&1; [ -d ~/unix-toolkit-tools/$_rp_old ] && mv ~/unix-toolkit-tools/$_rp_old ~/unix-toolkit-tools/$_rp_new; git -C ~/unix-toolkit-tools/$_rp_new remote set-url origin $_url"; then
        ok "rename propagated to all nodes"
    else
        warn "rename propagated with errors -- see worker output above"
    fi
}
