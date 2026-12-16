#!/usr/bin/env bash
# lib-ut/query.sh -- repo listing and filtering by tag or name
# sourced by ./ut; expects $TSV set by the entrypoint

# by default: all except archive
# if tag given: only that tag
#  repos_all -- print all repo names from TSV, no filtering

# ---------------------------------------------------------------------------
# TSV path cache: one pass at startup, O(1) lookups afterwards.
#
# repo_dir used to awk the whole TSV on every call. Any loop over R repos
# was O(R*N); with every repo touched that is O(N^2). The cache is loaded
# lazily on first use and rebuilt by _tsv_reload, which _tsv_publish calls
# after a registry mutation. Commands that mutate and then resolve a path
# (delete, rename) resolve BEFORE publishing, so they read the pre-mutation
# cache -- which is exactly the path they need to move or trash.
# ---------------------------------------------------------------------------
# declare -gA: los arrays deben ser globales aunque el modulo se sourcee
# desde dentro de una funcion (tests, otros consumidores). Un declare -A
# simple crearia variables locales al llamador y se perderian al salir.
declare -gA _UT_TSV_PATH=()
declare -gA _UT_TSV_STATE=()
_UT_TSV_LOADED=0

_ut_tsv_load() {
    _UT_TSV_PATH=()
    _UT_TSV_STATE=()
    [ -f "$TSV" ] || { _UT_TSV_LOADED=1; return 0; }
    local _n _t _d _s _o _p _tool
    while IFS=$'\t' read -r _n _t _d _s _o _p _tool; do
        [ -z "$_n" ] && continue
        case "$_n" in \#*) continue ;; esac
        _UT_TSV_PATH["$_n"]="$_p"
        _UT_TSV_STATE["$_n"]="$_s"
    done < "$TSV"
    _UT_TSV_LOADED=1
}

# _tsv_reload -- drop and rebuild the path cache. Called by _tsv_publish.
_tsv_reload() { _UT_TSV_LOADED=0; _ut_tsv_load; }

# repo_dir <repo> -- resolve the on-disk path for a repo.
# Column 6 of repos.tsv ("path") when it exists on disk, otherwise the
# standard location ($DST/<repo>). Single source of truth for locating a
# repo; callers must use this and never interpolate $DST directly.
repo_dir() {
    _rd_repo="$1"
    [ -z "$_rd_repo" ] && { err "repo_dir: empty repo"; return 1; }
    [ "$_UT_TSV_LOADED" -eq 1 ] || _ut_tsv_load
    _rd_path="${_UT_TSV_PATH[$_rd_repo]:-}"
    # Home-relative paths are portable across nodes and remain the clone
    # destination when the checkout does not exist yet.
    case "$_rd_path" in
        "~/"*) printf '%s/%s\n' "$HOME" "${_rd_path#\~/}"; return ;;
    esac
    # The path column is written on the machine that first registered the
    # repo. repos.tsv travels by git to every node, so on a different
    # platform (Termux absolute paths carried to Debian) that stored path
    # does not exist. When the stored path is stale, fall back to the
    # standard location under $DST. The repo name is the identity; the
    # path is a hint.
    if [ -n "$_rd_path" ] && [ -d "$_rd_path" ]; then
        printf '%s\n' "$_rd_path"
    else
        printf '%s\n' "$DST/$_rd_repo"
    fi
}

repos_all() {
    tail -n +2 "$TSV" | while IFS='	' read -r name tags desc state owner; do
        [ -z "$name" ] && continue
        printf '%s\n' "$name"
    done
}

#  repos_active -- print repo names where state == active
repos_active() {
    tail -n +2 "$TSV" | while IFS='	' read -r name tags desc state owner; do
        [ -z "$name" ] && continue
        [ "$state" = "active" ] && printf '%s\n' "$name"
    done
}

#  repos_touched -- union of every alias present in ~/.tasks/.ut-nodes/*.tsv,
#  intersected with the active rows of repos.tsv. That manifest is written by
#  ut ship / branch / distribute on every node and propagated through miko
#  sync, so it is the set of repos this ecosystem actually worked on. Using
#  it as the default scope keeps ut status/sync/push/diff O(touched), not
#  O(registered).
repos_touched() {
    _rt_dir="$HOME/.tasks/.ut-nodes"
    [ -d "$_rt_dir" ] || return 0
    [ "$_UT_TSV_LOADED" -eq 1 ] || _ut_tsv_load
    cat "$_rt_dir"/*.tsv 2>/dev/null | cut -f1 | sort -u | while IFS= read -r _rt_r; do
        [ -z "$_rt_r" ] && continue
        [ "${_UT_TSV_STATE[$_rt_r]:-}" = "active" ] || continue
        printf '%s\n' "$_rt_r"
    done
}

#  repos_for_target -- resolve a target to repo names.
#
#  Empty target   -> repos_touched (manifest). Falls back to repos_active
#                    with a warning when the manifest is empty, so a fresh
#                    node is not stuck with an empty scope.
#  "--all"        -> repos_active (the full registry). Explicit opt-in to
#                    O(registered) work; never the default.
#  "a,b,c"        -> union of the three.
#  tag or repo    -> as before.
repos_for_target() {
    _target="${1:-}"
    if [ -z "$_target" ]; then
        _touched="$(repos_touched)"
        if [ -n "$_touched" ]; then
            printf '%s\n' "$_touched"
            return 0
        fi
        warn "ut: no .ut-nodes manifest entries -- using all active repos"
        warn "ut: run any ut branch/ship/distribute <repo> to populate it"
        repos_active
        return 0
    fi
    if [ "$_target" = "--all" ]; then
        repos_active
        return 0
    fi
    case "$_target" in
        *,*)
            _seen=$(mktemp)
            # Split once under IFS=',' with set --, then iterate "$@" after
            # restoring IFS. The previous in-loop `IFS="$_oldifs"` broke the
            # for's word-splitting from the second iteration on: it would
            # treat "repo2,repo3" as one token and die.
            _oldifs="$IFS"; IFS=','
            set -- $_target
            IFS="$_oldifs"
            for _one in "$@"; do
                [ -z "$_one" ] && continue
                repos_for_target "$_one" | while IFS= read -r _r; do
                    grep -qxF "$_r" "$_seen" 2>/dev/null || { printf '%s\n' "$_r"; printf '%s\n' "$_r" >> "$_seen"; }
                done
            done
            rm -f "$_seen"
            return
            ;;
    esac
    _tmp_matched=$(mktemp)
    printf '0' > "$_tmp_matched"
    tail -n +2 "$TSV" | while IFS='	' read -r name tags desc state owner; do
        [ -z "$name" ] && continue
        case ",$tags," in
            *",$_target,"*)
                printf '%s\n' "$name"
                printf '1' > "$_tmp_matched"
                ;;
        esac
    done
    _matched=$(cat "$_tmp_matched"); rm -f "$_tmp_matched"
    if [ "$_matched" -eq 0 ]; then
        if grep -q "^${_target}	" "$TSV"; then
            printf '%s\n' "$_target"
        else
            die "unknown tag or repo: $_target -- intenta 'ut sync' primero si crees que deberia existir"
        fi
    fi
}

# ── subcommands ──────────────────────────────────────────────────────────────
cmd_list() {
    _tag="${1:-}"
    case "$_tag" in
        cloud)
            gh auth status >/dev/null 2>&1 || die "gh not authenticated -- run: gh auth login"
            info "cmd: gh repo list \"$GITHUB_USER\" --limit 200 --json name --jq '.[].name'"
            bold "repos en GitHub ($GITHUB_USER):"
            gh repo list "$GITHUB_USER" --limit 200 --json name --jq '.[].name' | sort | while IFS= read -r _r; do
                printf "  %s\n" "$_r"
            done
            return 0
            ;;
        local)
            # A repo is "local" if it is cloned somewhere on disk. Two
            # locations count: the standard $DST directory (legacy default)
            # and any path stored in repos.tsv column 6 (custom paths, e.g.
            # musical projects under ~/musiq/). Both are scanned and merged.
            info "cmd: find \"$DST\" -maxdepth 2 -name .git  +  repos.tsv column 6"
            bold "repos clonados localmente:"
            {
                # Standard location.
                if [ -d "$DST" ]; then
                    ( cd "$DST" && for _d in */; do
                        _d="${_d%/}"
                        [ -d "$_d/.git" ] && printf '%s\n' "$_d"
                    done )
                fi
                # Custom paths from repos.tsv column 6.
                awk -F'\t' 'NR>1 && $6 != "" {print $1}' "$TSV" | while IFS= read -r _r; do
                    [ -z "$_r" ] && continue
                    _p="$(repo_dir "$_r")"
                    [ -d "$_p/.git" ] && printf '%s\n' "$_r"
                done
            } | sort -u | while IFS= read -r _r; do
                printf "  %s\n" "$_r"
            done
            return 0
            ;;
        orphans)
            bold "clones locales no registrados en repos.tsv"
            info "cmd: find $DST -maxdepth 2 -name .git"
            [ -d "$DST" ] || { warn "no existe: $DST"; return 0; }
            _tmp_tsv=$(mktemp)
            tail -n +2 "$TSV" | cut -f1 | sort -u > "$_tmp_tsv"
            ( cd "$DST" && for _d in */; do
                _d="${_d%/}"
                [ -d "$_d/.git" ] && printf '%s\n' "$_d"
            done ) | sort -u | while IFS= read -r _r; do
                grep -qx "$_r" "$_tmp_tsv" || printf "  %s\n" "$_r"
            done
            rm -f "$_tmp_tsv"
            return 0
            ;;
        shared)
            gh auth status >/dev/null 2>&1 || die "gh not authenticated -- run: gh auth login"
            info "cmd: gh api \"/user/repos?affiliation=collaborator\" --paginate --jq '.[].full_name' | sort"
            bold "repos compartidos con $GITHUB_USER (colaborador):"
            gh api "/user/repos?affiliation=collaborator" --paginate --jq '.[].full_name' | sort | while IFS= read -r _r; do
                printf "  %s\n" "$_r"
            done
            return 0
            ;;
    esac
    if [ -n "$_tag" ] && ! grep -q ",$_tag," <(tail -n +2 "$TSV" | cut -f2 | sed 's/^/,/;s/$/,/') \
       && grep -q "^${_tag}	" "$TSV"; then
        bold "repos [repo: $_tag]:"
        tail -n +2 "$TSV" | awk -F'\t' '{print $1 "\001" $2 "\001" $3 "\001" $4 "\001" $5 "\001" $6 "\001" $7}' | while IFS=$'\001' read -r name tags desc state owner path tool; do
            [ "$name" = "$_tag" ] || continue
            _col="$(repo_color "$tool")"
            printf "  %s%-35s${Z} ${C}%-10s${Z} %s\n" "$_col" "$name" "$tags" "$desc"
        done
        return 0
    fi
    bold "repos${_tag:+ [tag: $_tag]}:"
    tail -n +2 "$TSV" | awk -F'\t' '
{
    tool = $7
    if (tool == "miau-dio") g = 1
    else if (tool == "pppdf") g = 2
    else if (tool == "ksite") g = 3
    else g = 4
    bucket[g] = bucket[g] $1 "\001" $2 "\001" $3 "\001" $4 "\001" $5 "\001" $6 "\001" $7 "\n"
}
END {
    for (g = 1; g <= 4; g++) printf "%s", bucket[g]
}' | while IFS=$'\001' read -r name tags desc state _ _ tool; do
    [ -z "$name" ] && continue
    if [ -n "$_tag" ]; then
        case ",$tags," in
            *",$_tag,"*) ;;
            *) continue ;;
        esac
    fi
    _col="$(repo_color "$tool")"
    printf "  %s%-35s${Z} ${C}%-10s${Z} %s\n" "$_col" "$name" "$tags" "$desc"
done
}


# cmd_path <repo> -- print the resolved on-disk path for a repo.
# Machine-readable (no colors, no extra text): designed to be consumed
# by remote distribute / scripts. Uses repo_dir, so custom paths from
# repos.tsv column 6 are honored.
cmd_path() {
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut path <repo>"
    repo_dir "$_repo"
}
