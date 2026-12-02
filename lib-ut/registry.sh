#!/usr/bin/env bash
# lib-ut/registry.sh -- edits repos.tsv: tag, add, untrack, unclone, pause,
# resume, archive, info
# sourced by ./ut; expects $TSV, $DST set by the entrypoint
#
# SCOPE TABLE -- three distinct operations, do not confuse them:
#   ut untrack <repo>  ->  publish registry removal; leave clone and GitHub intact.
#   ut unclone <repo>  ->  local clone moved to trash ONLY. Leaves repos.tsv
#                          and GitHub intact. Recoverable via maid restore.
#   ut delete  <repo>  ->  GitHub + repos.tsv + local clone (see admin.sh).
#                          Destructive and irreversible on GitHub.
# Legacy aliases (deprecated, keep working for one cycle):
#   ut rm     == ut untrack
#   ut remove == ut unclone

cmd_tag() {
    # ut tag <repo> <+tag|-tag>
    _repo="${1:-}"; _op="${2:-}"
    [ -z "$_repo" ] || [ -z "$_op" ] && die "usage: ut tag <repo> <+tag|-tag>"
    _addtag=""; _rmtag=""
    case "$_op" in
        +*) _addtag="${_op#+}" ;;
        -*) _rmtag="${_op#-}" ;;
        *)  die "op must start with + or -" ;;
    esac
    python3 - "$TSV" "$_repo" "$_addtag" "$_rmtag" << 'PYEOF'
import sys
tsv, repo, addtag, rmtag = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
lines = open(tsv).readlines()
out = []
found = False
for line in lines:
    parts = line.rstrip("\n").split("\t")
    if len(parts) >= 3 and parts[0] == repo:
        tags = [t for t in parts[1].split(",") if t]
        if addtag and addtag not in tags:
            tags.append(addtag)
        if rmtag and rmtag in tags:
            tags.remove(rmtag)
        parts[1] = ",".join(tags)
        found = True
        out.append("\t".join(parts) + "\n")
    else:
        out.append(line)
if not found:
    print(f"error: repo '{repo}' not found in repos.tsv"); sys.exit(1)
open(tsv, "w").writelines(out)
print(f"ok: {repo} tags updated")
PYEOF
}

# repo_url <repo> -- resolve the git clone URL for a repo name.
# The owner is read from repos.tsv column 5 (defaults to $GITHUB_USER).
# Single source of truth for URL construction; callers must not
# interpolate $GITHUB_USER themselves (ut#615).
repo_url() {
    _ru_repo="$1"
    _ru_owner=$(awk -F'\t' -v r="$_ru_repo" '$1==r {print $5; exit}' "$TSV")
    [ -z "$_ru_owner" ] && _ru_owner="$GITHUB_USER"
    printf 'git@github.com:%s/%s.git\n' "$_ru_owner" "$_ru_repo"
}

# _spec_parse <arg> -- classify a clone argument.
#   owner/repo -> "spec\t<owner>\t<repo>"
#   anything else -> "name\t\t<arg>"   (registered repo or tag, resolved later)
# Rejects absolute paths and ~ because they are not GitHub identifiers.
_spec_parse() {
    _sp_arg="${1:-}"
    case "$_sp_arg" in
        /*|~*) err "_spec_parse: not a GitHub spec: $_sp_arg"; return 1 ;;
    esac
    case "$_sp_arg" in
        */*)
            _sp_owner="${_sp_arg%%/*}"
            _sp_name="${_sp_arg#*/}"
            if [ -z "$_sp_owner" ] || [ -z "$_sp_name" ] || [ "${_sp_name#*/}" != "$_sp_name" ]; then
                err "_spec_parse: expected owner/repo, got: $_sp_arg"; return 1
            fi
            printf 'spec\t%s\t%s\n' "$_sp_owner" "$_sp_name"
            ;;
        *)
            printf 'name\t\t%s\n' "$_sp_arg"
            ;;
    esac
}

# _spec_url <kind> <owner> <name> -- clone URL for a spec or a name.
_spec_url() {
    _su_kind="$1" _su_owner="$2" _su_name="$3"
    if [ "$_su_kind" = "spec" ]; then
        printf 'git@github.com:%s/%s.git\n' "$_su_owner" "$_su_name"
    else
        repo_url "$_su_name"
    fi
}

# _spec_dir <kind> <owner> <name> -- on-disk path for a spec or a name.
_spec_dir() {
    _sd_kind="$1" _sd_owner="$2" _sd_name="$3"
    if [ "$_sd_kind" = "spec" ]; then
        printf '%s/%s\n' "$DST" "$_sd_name"
    else
        repo_dir "$_sd_name"
    fi
}

# _git_owner <path> -- owner derived from the clone's origin URL.
# Supports git@github.com:owner/repo.git and https://github.com/owner/repo.git.
# Prints the owner, or nothing if it cannot be derived.
_git_owner() {
    _go_url="$(git -C "$1" remote get-url origin 2>/dev/null)" || return 0
    case "$_go_url" in
        git@github.com:*)      _go_rest="${_go_url#git@github.com:}" ;;
        https://github.com/*)  _go_rest="${_go_url#https://github.com/}" ;;
        *)                     return 0 ;;
    esac
    printf '%s\n' "${_go_rest%%/*}"
}

# _registry_has <name> -- true if a row with this name exists in repos.tsv.
_registry_has() {
    grep -q "^${1}	" "$TSV"
}

# _registry_add <name> <owner> <tags> <desc> -- append a row to repos.tsv.
# Silent: no duplicate check (callers guard with _registry_has). Every
# auto-registered row carries the same convention so they are easy to
# spot: tags "uncat", desc "auto-registered".
_registry_add() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$3" "$4" "active" "$2" "" >> "$TSV"
}

# _registry_autoadd <name> <path> -- register a freshly cloned repo if
# it is not already in repos.tsv. Owner comes from the clone's origin;
# tags/desc use the "uncat" / "auto-registered" convention so these
# rows are easy to spot and refine later with `ut tag` / `ut edit`.
# Silent no-op when the repo already has a row.
_registry_autoadd() {
    _ra_name="$1" _ra_path="$2"
    _registry_has "$_ra_name" && return 0
    _ra_owner="$(_git_owner "$_ra_path")"
    [ -n "$_ra_owner" ] || _ra_owner="$GITHUB_USER"
    _registry_add "$_ra_name" "$_ra_owner" "uncat" "auto-registered"
}

cmd_reconcile() {
    # ut reconcile -- adopt local clones missing from repos.tsv.
    # Convention: a row exists iff <DST>/<name> is a git clone. This
    # command closes that invariant for clones created outside `ut clone`
    # (manual git clone, pre-existing orphans). Idempotent.
    mkdir -p "$DST"
    _rc_adopted=0
    for _rc_dir in "$DST"/*/; do
        [ -d "$_rc_dir/.git" ] || continue
        _rc_name="$(basename "$_rc_dir")"
        _registry_has "$_rc_name" && continue
        _registry_autoadd "$_rc_name" "${_rc_dir%/}"
        ok "adopted: $_rc_name"
        _rc_adopted=$((_rc_adopted+1))
    done
    if [ "$_rc_adopted" -eq 0 ]; then
        ok "reconcile: registry already matches clones under $DST"
    else
        ok "reconcile: $_rc_adopted repo(s) adopted"
        _tsv_publish "reconcile: adopt $_rc_adopted repo(s)"
    fi
}
cmd_untrack() {
    # ut untrack <repo> -- publish registry removal; retain local clone and GitHub.
    # Does NOT delete the local clone or the GitHub repo.
    # If you want to nuke everything, see: ut delete (admin.sh).
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut untrack <repo>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found in repos.tsv"
    python3 - "$TSV" "$_repo" << 'PYEOF'
import sys
tsv, repo = sys.argv[1], sys.argv[2]
lines = [l for l in open(tsv).readlines() if not l.startswith(repo + "\t")]
open(tsv, "w").writelines(lines)
print(f"ok: {repo} removed from repos.tsv")
PYEOF
    _tsv_publish "untrack $_repo" || return 1
    warn "local clone NOT removed -- delete $(repo_dir "$_repo") manually if needed"
}

# DEPRECATED: kept one cycle for backwards compatibility. Use 'ut untrack'.
cmd_rm() { warn "ut rm is deprecated, use: ut untrack"; cmd_untrack "$@"; }

cmd_unclone() {
    # ut unclone <repo> -- moves the LOCAL clone to trash ONLY.
    # Leaves repos.tsv and GitHub intact. Recoverable via maid restore.
    # If you want to nuke everything, see: ut delete (admin.sh).
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut unclone <repo>"
    target="$(repo_dir "$_repo")"
    info "cmd: git -C \"$target\" status --short && maid trash \"$target\""
    [ -e "$target/.git" ] || die "$_repo not cloned locally at $target"
    _ahead=$(git -C "$target" rev-list --count @{u}..HEAD 2>/dev/null || echo 0)
    _dirty=$(git -C "$target" status --short 2>/dev/null | wc -l | tr -d ' ')
    if [ "$_ahead" -gt 0 ] || [ "$_dirty" -gt 0 ]; then
        warn "$_repo has $_ahead unpushed commit(s) and $_dirty uncommitted change(s)"
        printf "remove anyway? [y/N] "
        read -r _ans
        case "$_ans" in
            y|Y) : ;;
            *) info "aborted"; return 0 ;;
        esac
    fi
    if maid trash "$target"; then
        ok "$_repo removed locally (recoverable via maid restore) -- still in GitHub"
    else
        err "$_repo -- trash failed"
    fi
}

# DEPRECATED: kept one cycle for backwards compatibility. Use 'ut unclone'.
cmd_remove() { warn "ut remove is deprecated, use: ut unclone"; cmd_unclone "$@"; }

cmd_pause() {
    _repo="${1:-}"; [ -z "$_repo" ] && die "usage: ut pause <repo>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found"
    python3 - "$TSV" "$_repo" pause << 'PYEOF'
import sys; tsv,repo,state=sys.argv[1],sys.argv[2],sys.argv[3]
lines=open(tsv).readlines()
out=[]
for l in lines:
    p=l.rstrip('\n').split('\t')
    if len(p)>=4 and p[0]==repo: p[3]=state; out.append('\t'.join(p)+'\n')
    else: out.append(l)
open(tsv,'w').writelines(out); print(f"ok: {repo} -> {state}")
PYEOF
}

cmd_resume() { _repo="${1:-}"; [ -z "$_repo" ] && die "usage: ut resume <repo>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found"
    python3 - "$TSV" "$_repo" active << 'PYEOF'
import sys; tsv,repo,state=sys.argv[1],sys.argv[2],sys.argv[3]
lines=open(tsv).readlines()
out=[]
for l in lines:
    p=l.rstrip('\n').split('\t')
    if len(p)>=4 and p[0]==repo: p[3]=state; out.append('\t'.join(p)+'\n')
    else: out.append(l)
open(tsv,'w').writelines(out); print(f"ok: {repo} -> {state}")
PYEOF
}

cmd_archive() { _repo="${1:-}"; [ -z "$_repo" ] && die "usage: ut archive <repo>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found"
    python3 - "$TSV" "$_repo" archived << 'PYEOF'
import sys; tsv,repo,state=sys.argv[1],sys.argv[2],sys.argv[3]
lines=open(tsv).readlines()
out=[]
for l in lines:
    p=l.rstrip('\n').split('\t')
    if len(p)>=4 and p[0]==repo: p[3]=state; out.append('\t'.join(p)+'\n')
    else: out.append(l)
open(tsv,'w').writelines(out); print(f"ok: {repo} -> {state}")
PYEOF
}

cmd_info() {
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut info <repo>"
    _row=$(grep "^$_repo	" "$TSV") || die "$_repo not found in repos.tsv"
    bold "── $_repo ──"
    printf '%s\n' "$_row" | awk -F'\t' '{printf "tags:  %s\ndesc:  %s\nstate: %s\nowner: %s\n", $2, $3, $4, $5}'
    _target="$(repo_dir "$_repo")"
    if [ -e "$_target/.git" ]; then
        printf "remote: "; git -C "$_target" remote get-url origin
        printf "branch: "; git -C "$_target" rev-parse --abbrev-ref HEAD
        _ahead=$(git -C "$_target" rev-list --count @{u}..HEAD 2>/dev/null || echo 0)
        _dirty=$(git -C "$_target" status --short 2>/dev/null | wc -l | tr -d ' ')
        printf "ahead:  %s  dirty: %s\n" "$_ahead" "$_dirty"
        bold "recent commits:"
        git -C "$_target" log --oneline -5
    else
        warn "not cloned on this device"
    fi
}
