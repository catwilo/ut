#!/usr/bin/env bash
# lib-ut/status.sh -- repo git state reporting and dirty/drift checks
# sourced by ./ut; expects $TSV, $DST, $GITHUB_USER set by the entrypoint

#  repo_state <target> -- single source of repo git state
#  echoes: "<branch> <ahead> <behind> <dirty> <untracked> <stash>"
repo_state() {
    _t="$1"
    if ! git -C "$_t" rev-parse --git-dir >/dev/null 2>&1; then
        printf 'ERROR 0 0 0 0 0\n'
        return 0
    fi
    _br="$(git -C "$_t" branch --show-current)"
    _br="${_br:-?}"
    _ah="$(git -C "$_t" rev-list --count @{u}..HEAD 2>/dev/null || printf '0')"
    _bh="$(git -C "$_t" rev-list --count "HEAD..@{u}" 2>/dev/null || printf '0')"
    _dt=0
    _ut=0
    _status_lines="$(git -C "$_t" status --short)"
    while IFS= read -r _status_line; do
        case "$_status_line" in
            \?\?*) _ut=$((_ut + 1)) ;;
            "") ;;
            *) _dt=$((_dt + 1)) ;;
        esac
    done <<< "$_status_lines"
    _st="$(git -C "$_t" stash list --format='%gd' | wc -l | tr -d ' ')"
    printf '%s %s %s %s %s %s\n' "$_br" "$_ah" "$_bh" "$_dt" "$_ut" "${_st:-0}"
}

cmd_status() {
    _status_refresh=0
    _tag=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --refresh|--remote) _status_refresh=1 ;;
            --all)
                [ -z "$_tag" ] || die "usage: ut status [--refresh] [repo|--all]"
                _tag="--all"
                ;;
            --*) die "unknown status option: $1 -- usage: ut status [--refresh] [repo|--all]" ;;
            *)
                [ -z "$_tag" ] || die "usage: ut status [--refresh] [repo|--all]"
                _tag="$1"
                ;;
        esac
        shift
    done

    _tmp=$(mktemp "${TMPDIR:-/tmp}/ut-status-count.XXXXXX")
    _missing_file=$(mktemp "${TMPDIR:-/tmp}/ut-status-missing.XXXXXX")
    _cloud=$(mktemp "${TMPDIR:-/tmp}/ut-status-cloud.XXXXXX")
    _conflicts_file=$(mktemp "${TMPDIR:-/tmp}/ut-status-conflicts.XXXXXX")
    _snap_dir=$(mktemp -d "${TMPDIR:-/tmp}/ut-status.XXXXXX")
    trap 'rm -f "$_tmp" "$_missing_file" "$_cloud" "$_conflicts_file"; rm -rf "$_snap_dir"' EXIT
    printf "0 0\n" > "$_tmp"
    _remote_nodes=""
    _cloud_available=0

    if [ "$_status_refresh" -eq 1 ]; then
        info "live refresh enabled: fetching origins and checking active nodes"
        _gh_bin="$(type -P gh || true)"
        if [ -n "$_gh_bin" ]; then
            if gh auth status; then
                if cloud_snapshot "$_cloud"; then
                    _cloud_available=1
                else
                    warn "GitHub snapshot failed; cloud drift check skipped"
                fi
            else
                warn "GitHub snapshot skipped: gh is not authenticated"
            fi
        else
            warn "GitHub snapshot skipped: gh is unavailable"
        fi
        if ! _remote_nodes="$(_nina_remote_nodes)"; then
            warn "nina status --remote-only failed; live node checks skipped"
        fi
    else
        info "local snapshot only; no fetch, GitHub request, or SSH probe"
        info "use: ut status --refresh [repo|--all] for live checks"
    fi

    repos_for_target "$_tag" | while IFS= read -r repo; do
        read -r _t _i < "$_tmp"
        target="$(repo_dir "$repo")"
        if [ ! -e "$target/.git" ]; then
            printf '%s\n' "$repo" >> "$_missing_file"
            continue
        fi
        _t=$((_t + 1))

        if [ "$_status_refresh" -eq 1 ]; then
            _remotes="$(git -C "$target" remote)"
            case " $_remotes " in
                *" origin "*) ;;
                *)
                    warn "$repo  no origin remote; fetch skipped"
                    _i=$((_i + 1))
                    printf '%s %s\n' "$_t" "$_i" > "$_tmp"
                    continue
                    ;;
            esac
            info "cmd: git -C \"$target\" fetch --quiet origin"
            if ! git -C "$target" fetch --quiet origin; then
                _rem="$(git -C "$target" remote get-url origin || printf 'unknown')"
                err "$repo  remote unreachable: $_rem"
                _i=$((_i + 1))
                printf '%s %s\n' "$_t" "$_i" > "$_tmp"
                continue
            fi
        fi

        if [ "$_status_refresh" -eq 1 ]; then
            mkdir -p "$_snap_dir/$repo"
            {
                git -C "$target" status --short
                git -C "$target" branch -v --no-merged main
                git -C "$target" log --oneline -5
            } > "$_snap_dir/$repo/local"
            _remote_origin="$(git -C "$target" rev-parse --verify --quiet origin/main || true)"
        else
            _remote_origin=""
        fi
        _state="$(repo_state "$target")"
        read -r _br _a _b _d _u _s <<< "$_state"
        if [ "$_br" = "ERROR" ]; then
            err "$repo  git read failed"
            _i=$((_i + 1))
            printf '%s %s\n' "$_t" "$_i" > "$_tmp"
            continue
        fi

        # Unmerged index entries are the authoritative indication of an
        # unresolved merge/rebase/cherry-pick conflict.
        _conflict_paths="$(git -C "$target" diff --name-only --diff-filter=U)"
        if [ -n "$_conflict_paths" ]; then
            _conflict_count="$(printf '%s\n' "$_conflict_paths" | wc -l | tr -d ' ')"
            _conflict_preview="$(printf '%s\n' "$_conflict_paths" | sed -n '1,3p' | paste -sd ', ' -)"
            [ "$_conflict_count" -le 3 ] || _conflict_preview="$_conflict_preview, ..."
            printf '%s\t%s archivo(s) con conflicto: %s\n' "$repo" "$_conflict_count" "$_conflict_preview" >> "$_conflicts_file"
        fi

        _others="$(git -C "$target" branch --format='%(refname:short)' | grep -v '^main$' || true)"
        _drift=0
        _owner="$(awk -F'\t' -v r="$repo" '$1==r {print $5; exit}' "$TSV")"
        if [ "$_cloud_available" -eq 1 ] && { [ "$_owner" = "$GITHUB_USER" ] || [ -z "$_owner" ]; }; then
            [ -s "$_cloud" ] && ! grep -qx "$repo" "$_cloud" && _drift=1
        fi

        if [ "$_d" -eq 0 ] && [ "$_u" -eq 0 ] && [ "$_a" -eq 0 ] && [ "$_b" -eq 0 ] && [ "$_s" -eq 0 ] && [ "$_br" = "main" ] && [ -z "$_others" ] && [ "$_drift" -eq 0 ]; then
            if [ "$_status_refresh" -eq 1 ]; then
                ok "$repo  clean"
            else
                ok "$repo  clean (cached refs)"
            fi
            if [ "$_status_refresh" -eq 1 ]; then
                info "  cmd: git log --oneline -5"
                git -C "$target" log --oneline -5
            fi
        else
            _i=$((_i + 1))
            bold "$repo"
            _flags=""
            [ "$_d" -gt 0 ] && _flags="${_flags}dirty:$_d "
            [ "$_u" -gt 0 ] && _flags="${_flags}untracked:$_u "
            [ "$_a" -gt 0 ] && _flags="${_flags}ahead:$_a "
            [ "$_b" -gt 0 ] && _flags="${_flags}behind:$_b "
            [ "$_s" -gt 0 ] && _flags="${_flags}stash:$_s "
            [ "$_br" != "main" ] && _flags="${_flags}branch:$_br "
            [ "$_drift" -eq 1 ] && _flags="${_flags}drift "
            [ -n "$_flags" ] && warn "  $_flags"
            info "  cmd: git status --short"
            git -C "$target" status --short
            info "  cmd: git branch -v --no-merged main"
            git -C "$target" branch -v --no-merged main
            info "  cmd: git log --oneline -5"
            git -C "$target" log --oneline -5
            if [ -n "$_others" ]; then
                while IFS= read -r _b_name; do
                    [ -z "$_b_name" ] && continue
                    _n="$(git -C "$target" rev-list --count "main..$_b_name" || printf '0')"
                    warn "  branch: $_b_name (+$_n)"
                done <<< "$_others"
            fi
        fi

        if [ "$_status_refresh" -eq 1 ] && [ -n "$_remote_nodes" ]; then
            while IFS=' ' read -r alias _ip _user _port _kind _os; do
                [ -z "$alias" ] && continue
                _mfs_tsv="$HOME/.tasks/.ut-nodes/$alias.tsv"
                _mfs_last=""
                [ -f "$_mfs_tsv" ] && _mfs_last="$(awk -F'\t' -v r="$repo" '$1==r{last=$2} END{print last}' "$_mfs_tsv")"
                if [ -n "$_remote_origin" ] && [ -n "$_mfs_last" ] && [ "$_mfs_last" = "$_remote_origin" ]; then
                    ok "  node $alias: in sync (manifest)"
                    continue
                fi
                info "cmd: nya $alias remote status for $repo"
                _nya_raw="$(mktemp "${TMPDIR:-/tmp}/ut-status-node.XXXXXX")"
                if nya -m mix "$alias" "remote_repo=\$(ut path '$repo') && cd \"\$remote_repo\" && git fetch --quiet origin && { git status --short; git branch -v --no-merged main; git log --oneline -5; }" < /dev/null > "$_nya_raw"; then
                    sed "s/^\[$alias\] //" "$_nya_raw" > "$_snap_dir/$repo/$alias"
                else
                    sed "s/^\[$alias\] //" "$_nya_raw" > "$_snap_dir/$repo/$alias"
                    : > "$_snap_dir/$repo/$alias.unreach"
                fi
                rm -f "$_nya_raw"
            done <<< "$_remote_nodes"
        fi

        for _snap in "$_snap_dir/$repo"/*; do
            [ -f "$_snap" ] || continue
            _node="$(basename "$_snap")"
            [ "$_node" = "local" ] && continue
            if [ -f "$_snap.unreach" ]; then
                warn "  node $_node: unreachable"
                continue
            fi
            if ! diff -q "$_snap_dir/$repo/local" "$_snap" >/dev/null 2>&1; then
                warn "  node $_node: DIFF vs local"
                diff -u "$_snap_dir/$repo/local" "$_snap" | while IFS= read -r _dl; do
                    case "$_dl" in
                        ---*|+++*|@@*) continue ;;
                        -*) warn "    local:  ${_dl#-}" ;;
                        +*) warn "    $_node: ${_dl#+}" ;;
                    esac
                done
            elif [ "$_status_refresh" -eq 1 ]; then
                ok "  node $_node: in sync"
            fi
        done
        printf '%s %s\n' "$_t" "$_i" > "$_tmp"
    done

    read -r _total _issues < "$_tmp"
    if [ -s "$_missing_file" ]; then
        bold "repos not cloned locally (not inspected):"
        sort "$_missing_file" | while IFS= read -r _missing; do
            [ -n "$_missing" ] && printf '  %s\n' "$_missing"
        done
    fi
    if [ -s "$_conflicts_file" ]; then
        bold "repos con conflictos sin resolver:"
        while IFS= read -r _conflict_line; do
            printf '  %s\n' "$_conflict_line"
        done < "$_conflicts_file"
    fi
    _missing_count=0
    [ ! -s "$_missing_file" ] || _missing_count="$(wc -l < "$_missing_file" | tr -d ' ')"
    _clean=$((_total - _issues))
    bold "[$_total inspected]  $_clean clean   $_issues with problems   $_missing_count not cloned"
}

# cloud_snapshot <outfile> -- write GitHub repo names; nonzero on API failure.
cloud_snapshot() {
    _cloud_repos="$(gh api --paginate "user/repos?per_page=100&affiliation=owner" --jq '.[].name')" || return 1
    printf '%s\n' "$_cloud_repos" | sort -u > "$1"
}

