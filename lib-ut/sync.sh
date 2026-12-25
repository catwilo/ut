#!/usr/bin/env bash
# lib-ut/sync.sh -- local git operations: sync, fetch, push, run, clone,
# install, diff, branch, ship
# sourced by ./ut; expects $TSV, $DST, $GITHUB_USER set by the entrypoint
# depends on lib-ut/changelog.sh (log_change, used by cmd_push)

_sync_print() {
    local stream="$1" line="$2" ending=$'\n'
    [ -t "$stream" ] && ending=$'\r\n'
    printf '%s%s' "$line" "$ending" >&"$stream"
}

_sync_log() {
    local file="$1" line
    [ -s "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line//$'\r'/}"
        _sync_print 1 "      $line"
    done < <(tail -n 8 "$file")
}

cmd_sync() {
    _tag="${1:-}"
    _sync_print 1 "${H}SYNC${Z}  ·  ut"
    _self="$(dirname "$(realpath "$0")")"
    _err=$(mktemp "${TMPDIR:-/tmp}/ut-selfupdate-err.XXXXXX")
    if git -C "$_self" pull --rebase --autostash >"$_err" 2>&1; then
        _sync_print 1 "  ut  ·  ${G}actualizado${Z}"
    else
        _sync_print 1 "  ut  ·  ${R}ERROR al actualizar${Z}"
        _sync_log "$_err"
    fi
    rm -f "$_err"
    gh auth status >/dev/null 2>&1 || die "gh not authenticated — run: gh auth login"
    mkdir -p "$DST"
    # Fan-out paralelo: mismo patron que cmd_fetch. La lista lleva
    # repo<TAB>target<TAB>url por linea para que cada worker no tenga
    # que resolver paths ni leer el TSV. TSV y GITHUB_USER se exportan
    # para que repo_url funcione dentro del worker sh.
    export TSV GITHUB_USER
    _pairs=$(repos_for_target "$_tag" | while IFS= read -r _r; do
        [ -z "$_r" ] && continue
        [ "$_r" = "unix-toolkit" ] && continue
        printf '%s\t%s\t%s\n' "$_r" "$(repo_dir "$_r")" "$(repo_url "$_r")"
    done)
    _sync_print 1 ""
    _sync_print 1 "${H}REPOSITORIOS${Z}"
    _outfile=$(mktemp "${TMPDIR:-/tmp}/ut-sync-out.XXXXXX")
    _err_dir=$(mktemp -d "${TMPDIR:-/tmp}/ut-sync-err.XXXXXX")
    export _err_dir
    if [ -n "$_pairs" ]; then
        printf '%s\n' "$_pairs" | xargs -P 8 -d '\n' -I{} sh -c '
            _r="${1%%	*}"; _rest="${1#*	}"; _p="${_rest%%	*}"; _u="${_rest#*	}"
            _log="$_err_dir/$_r.log"
            if [ -e "$_p/.git" ]; then
                _branch=$(git -C "$_p" branch --show-current)
                if git -C "$_p" rev-parse --abbrev-ref --symbolic-full-name @{u} >/dev/null 2>&1; then
                    if git -C "$_p" pull --rebase --autostash >"$_log" 2>&1; then
                        printf "ok\\t%s\\tupdated\\n" "$_r"
                    else
                        printf "fail\\t%s\\tpull failed\\n" "$_r"
                    fi
                elif [ "$_branch" = main ]; then
                    if git -C "$_p" branch --set-upstream-to=origin/main main >"$_log" 2>&1 && git -C "$_p" pull --rebase --autostash >>"$_log" 2>&1; then
                        printf "ok\\t%s\\tupdated\\n" "$_r"
                    else
                        printf "fail\\t%s\\tpull failed\\n" "$_r"
                    fi
                elif git -C "$_p" pull --rebase --autostash origin main >"$_log" 2>&1; then
                    printf "ok\\t%s\\tupdated\\n" "$_r"
                else
                    printf "fail\\t%s\\tpull failed\\n" "$_r"
                fi
            else
                if git clone "$_u" "$_p" >"$_log" 2>&1; then
                    printf "ok\\t%s\\tcloned\\n" "$_r"
                else
                    printf "fail\\t%s\\tclone failed\\n" "$_r"
                fi
            fi' _ {} > "$_outfile"
    fi
    errors=0
    _name_width=$(printf '%s\n' "$_pairs" | awk -F '\t' 'length($1)>n {n=length($1)} END {print (n<11 ? 11 : n)}')
    _sync_print 1 "  $(printf '%-*s  %s' "$_name_width" REPOSITORIO RESULTADO)"
    while IFS=$'\t' read -r _st _r _what; do
        case "$_st" in
            ok)   _sync_print 1 "  $(printf '%-*s  ' "$_name_width" "$_r")${G}${_what}${Z}" ;;
            fail)
                _sync_print 1 "  $(printf '%-*s  ' "$_name_width" "$_r")${R}ERROR: ${_what}${Z}"
                _sync_log "$_err_dir/$_r.log"
                errors=$((errors+1))
                ;;
        esac
    done < <(sort -t $'\t' -k2,2 "$_outfile")
    rm -f "$_outfile"; rm -rf "$_err_dir"
    _sync_print 1 ""
    if [ "$errors" -ne 0 ]; then
        _sync_print 1 "${R}SYNC  ·  $errors repo(s) failed${Z}"
        exit 1
    fi
    _sync_print 1 "${G}SYNC  ·  all repos synced${Z}"
}

cmd_fetch() {
    _tag="${1:-}"
    _errfile=$(mktemp "${TMPDIR:-/tmp}/ut-fetch-err.XXXXXX")
    _outfile=$(mktemp "${TMPDIR:-/tmp}/ut-fetch-out.XXXXXX")
    _err_dir=$(mktemp -d "${TMPDIR:-/tmp}/ut-fetch-err.XXXXXX")
    export _err_dir
    printf '0' > "$_errfile"

    # Build a "name<TAB>path" list (repo_dir resolves custom paths), then
    # fan out the fetch across 8 workers. Path is baked into each line so
    # the parallel worker never has to look anything up.
    _pairs=$(repos_for_target "$_tag" | while IFS= read -r _r; do
        [ -z "$_r" ] && continue
        printf '%s\t%s\n' "$_r" "$(repo_dir "$_r")"
    done)
    if [ -n "$_pairs" ]; then
        printf '%s\n' "$_pairs" | xargs -P 8 -d '\n' -I{} sh -c \
            '_r="${1%%	*}"; _p="${1#*	}"
             if [ -d "$_p/.git" ]; then
                 if git -C "$_p" fetch --quiet >"$_err_dir/$_r.log" 2>&1; then
                     printf "ok %s\n" "$_r"
                 else
                     printf "fail %s\n" "$_r"
                 fi
             fi' _ {} \
            > "$_outfile"
    fi

    while IFS= read -r _line; do
        case "$_line" in
            ok*)   ok  "${_line#ok }" ;;
            fail*)
                _r="${_line#fail }"
                err "$_r — fetch failed"
                [ -s "$_err_dir/$_r.log" ] && sed "s/^/    /" "$_err_dir/$_r.log" >&2
                ;;
        esac
    done < "$_outfile"

    _errors=$(grep -c "^fail" "$_outfile" 2>/dev/null || true)
    _errors="${_errors:-0}"
    rm -f "$_errfile" "$_outfile"; rm -rf "$_err_dir"
    if [ "$_errors" -ne 0 ]; then
        err "${_errors} repo(s) failed"; exit 1
    fi
    ok "all repos fetched"
}

cmd_push() {
    _tag="${1:-}"
    _self="$(dirname "$(realpath "$0")")"
    # push self (ut) first
    _ahead=$(git -C "$_self" rev-list --count @{u}..HEAD 2>/dev/null || echo 0)
    if [ "$_ahead" -gt 0 ]; then
        info "ut — pushing $_ahead commit(s)..."
        if git -C "$_self" push; then
            ok "ut pushed"; log_change "ut" "push"
        else
            err "ut — push failed"
        fi
    fi
    # push all tool repos en paralelo. Mismo patron que cmd_fetch: la
    # lista lleva repo<TAB>target<TAB>ahead por linea, cada worker
    # pushea solo si hay commits pendientes, y log_change corre en el
    # padre (despues del fan-out) para no serializar el acceso al
    # archivo de changelog.
    _pairs=$(repos_for_target "$_tag" | while IFS= read -r _r; do
        [ -z "$_r" ] && continue
        _t="$(repo_dir "$_r")"
        [ -e "$_t/.git" ] || continue
        _a="$(git -C "$_t" rev-list --count @{u}..HEAD 2>/dev/null || echo 0)"
        [ "${_a:-0}" -gt 0 ] || continue
        printf '%s\t%s\t%s\n' "$_r" "$_t" "$_a"
    done)
    _outfile=$(mktemp "${TMPDIR:-/tmp}/ut-push-out.XXXXXX")
    _err_dir=$(mktemp -d "${TMPDIR:-/tmp}/ut-push-err.XXXXXX")
    export _err_dir
    if [ -n "$_pairs" ]; then
        printf '%s\n' "$_pairs" | xargs -P 8 -d '\n' -I{} sh -c '
            _r="${1%%	*}"; _rest="${1#*	}"; _p="${_rest%%	*}"; _a="${_rest#*	}"
            if git -C "$_p" push >"$_err_dir/$_r.log" 2>&1; then
                printf "ok\\t%s\\n" "$_r"
            else
                printf "fail\\t%s\\n" "$_r"
            fi' _ {} > "$_outfile"
    fi
    while IFS=$'\t' read -r _st _r; do
        case "$_st" in
            ok)   ok "$_r pushed"; log_change "$_r" "push" ;;
            fail)
                err "$_r — push failed"
                [ -s "$_err_dir/$_r.log" ] && sed "s/^/    /" "$_err_dir/$_r.log" >&2
                ;;
        esac
    done < "$_outfile"
    rm -f "$_outfile"; rm -rf "$_err_dir"
    # post-push status report, scoped to the same target that was pushed.
    # With the new default (empty = touched repos), leaving this bare
    # would show a different set than the one just pushed.
    echo ""
    cmd_status "$_tag"
}

cmd_run() {
    _cmd="${1:-}"
    [ -z "$_cmd" ] && die "usage: ut run '<comando>' [repo|tag|--all]"
    shift
    _tag="${1:-}"
    repos_for_target "$_tag" | while IFS= read -r repo; do
        target="$(repo_dir "$repo")"
        [ -e "$target/.git" ] || { warn "$repo — not cloned, skipping"; continue; }
        bold "── $repo ──"
        (cd "$target" && eval "$_cmd") || err "$repo — command failed"
    done
}

# _clone_run <pairs> -- clone every line of <pairs> in parallel.
# Each line is: skip<TAB><repo><TAB><path> or clone<TAB><repo><TAB><path><TAB><url>.
# Existing clones are reported as skip without spending a worker.
# Exits non-zero if any clone failed.
_clone_run() {
    _cr_pairs="${1:-}"
    [ -z "$_cr_pairs" ] && return 0
    _outfile=$(mktemp "${TMPDIR:-/tmp}/ut-clone-out.XXXXXX")
    _err_dir=$(mktemp -d "${TMPDIR:-/tmp}/ut-clone-err.XXXXXX")
    export _err_dir
    _clone_lines=$(printf '%s\n' "$_cr_pairs" | awk -F'\t' '$1=="clone"')
    if [ -n "$_clone_lines" ]; then
        printf '%s\n' "$_clone_lines" | xargs -P 8 -d '\n' -I{} sh -c '
            _rest="${1#*	}"
            _r="${_rest%%	*}"
            _rest="${_rest#*	}"
            _p="${_rest%%	*}"
            _u="${_rest#*	}"
            if git clone "$_u" "$_p" >"$_err_dir/$_r.log" 2>&1; then
                printf "ok\\t%s\\t%s\\n" "$_r" "$_p"
            else
                printf "fail\\t%s\\t%s\\n" "$_r" "$_p"
            fi' _ {} > "$_outfile"
    fi
    _errors=0
    _newly_registered=0
    while IFS=$'\t' read -r _kind _r _p; do
        case "$_kind" in
            skip)  info "$_r — already cloned, skipping" ;;
            ok)
                ok "$_r cloned"
                if ! _registry_has "$_r"; then
                    _registry_autoadd "$_r" "$_p"
                    _newly_registered=$((_newly_registered+1))
                fi
                ;;
            fail)
                err "$_r — clone failed"
                [ -s "$_err_dir/$_r.log" ] && sed "s/^/    /" "$_err_dir/$_r.log" >&2
                _errors=$((_errors+1))
                ;;
        esac
    done < <(printf '%s\n' "$_cr_pairs" | awk -F'\t' '$1=="skip"'; cat "$_outfile")
    rm -f "$_outfile"; rm -rf "$_err_dir"
    if [ "$_newly_registered" -gt 0 ]; then
        ok "auto-registered $_newly_registered repo(s)"
        _tsv_publish "auto-register $_newly_registered repo(s)"
    fi
    [ "$_errors" -eq 0 ]
}

# _clone_batch <args...> -- build pairs for the batch mode (registered
# repos, tags, --all, comma lists, empty = touched). No argument here
# may contain a slash: that is the explicit mode, handled by _clone_specs.
_clone_batch() {
    _cb_list() {
        if [ "$#" -eq 0 ]; then
            repos_for_target ""
        else
            for _a in "$@"; do repos_for_target "$_a"; done
        fi
    }
    _cb_list "$@" | while IFS= read -r _r; do
        [ -z "$_r" ] && continue
        _t="$(repo_dir "$_r")"
        if [ -e "$_t/.git" ]; then
            printf 'skip\t%s\t%s\n' "$_r" "$_t"
        else
            printf 'clone\t%s\t%s\t%s\n' "$_r" "$_t" "$(repo_url "$_r")"
        fi
    done
}

# _clone_specs <owner/repo...> -- build pairs for explicit GitHub specs.
# Each spec clones to $DST/<repo>; the owner only affects the URL.
_clone_specs() {
    for _arg in "$@"; do
        _parsed="$(_spec_parse "$_arg")" || return 1
        IFS=$'\t' read -r _kind _owner _name <<SPEC
$_parsed
SPEC
        [ "$_kind" = "spec" ] || die "_clone_specs: not a spec: $_arg"
        _path="$(_spec_dir "$_kind" "$_owner" "$_name")"
        _url="$(_spec_url "$_kind" "$_owner" "$_name")"
        if [ -e "$_path/.git" ]; then
            printf 'skip\t%s\t%s\n' "$_name" "$_path"
        else
            printf 'clone\t%s\t%s\t%s\n' "$_name" "$_path" "$_url"
        fi
    done
}

cmd_clone() {
    gh auth status >/dev/null 2>&1 || die "gh not authenticated — run: gh auth login"
    mkdir -p "$DST"
    # Explicit mode: any argument contains a slash -> every argument must
    # be owner/repo. Batch mode: no slash -> registered names, tags, or
    # --all. Mixing the two is an error, not a guess.
    _explicit=0
    for _a in "$@"; do
        case "$_a" in */*) _explicit=1; break ;; esac
    done
    _pairs=""
    if [ "$_explicit" -eq 1 ]; then
        for _a in "$@"; do
            case "$_a" in */*) ;; *) die "ut clone: mixing owner/repo with names/tags is not allowed ($_a)" ;; esac
        done
        _pairs="$(_clone_specs "$@")" || die "ut clone: invalid spec"
    else
        _pairs="$(_clone_batch "$@")"
    fi
    _clone_run "$_pairs" || { err "one or more clones failed"; exit 1; }
    ok "all repos cloned"
    printf '\n'; cmd_list local
}

cmd_diff() {
    _tag="${1:-}"
    _found=0
    while IFS= read -r repo; do
        target="$(repo_dir "$repo")"
        [ -e "$target/.git" ] || continue
        _dirty=$(git -C "$target" status --short 2>/dev/null)
        if [ -n "$_dirty" ]; then
            bold "── $repo ──"
            git -C "$target" diff --stat
            _found=1
        fi
    done < <(repos_for_target "$_tag")
    [ "$_found" -eq 0 ] && ok "no uncommitted changes"
}

cmd_ship() {
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut ship <repo>"
    _target="$(repo_dir "$_repo")"
    [ -e "$_target/.git" ] || die "$_repo not cloned at $_target"
    _branch=$(git -C "$_target" rev-parse --abbrev-ref HEAD)
    [ "$_branch" = "main" ] && die "already on main — nothing to ship"
    git -C "$_target" fetch origin || die "fetch failed"
    _open_branches="$(git -C "$_target" branch --no-merged main --format='%(refname:short)')"
    _open_branches="$(printf '%s\n' "$_open_branches" | while IFS= read -r _candidate; do
        [ "$_candidate" = "$_branch" ] || [ -z "$_candidate" ] || printf '%s\n' "$_candidate"
    done)"
    [ -z "$_open_branches" ] || die "$_repo has other unmerged branches: $_open_branches
Ship or remove them before shipping $_branch."
    if ! git -C "$_target" merge-base --is-ancestor origin/main HEAD; then
        info "rebasing $_branch onto origin/main..."
        git -C "$_target" rebase origin/main || die "rebase failed — resolve conflicts then re-run"
    fi
    info "merging $_branch -> main..."
    git -C "$_target" checkout main || die "checkout main failed"
    git -C "$_target" merge "$_branch" --ff-only || die "merge failed"
    info "pushing main..."
    git -C "$_target" push origin main || die "push failed"
    info "deleting branch $_branch..."
    git -C "$_target" branch -d "$_branch" && ok "branch $_branch deleted"
    # Delete the remote branch on origin if it exists. ut branch never
    # pushes, but the user may push manually to test on another node
    # before ship; that remote branch must not outlive the merge.
    if git -C "$_target" rev-parse --verify "origin/$_branch" >/dev/null 2>&1; then
        info "deleting remote branch origin/$_branch..."
        if git -C "$_target" push origin --delete "$_branch"; then
            ok "remote branch origin/$_branch deleted"
        else
            warn "could not delete origin/$_branch -- delete manually: git -C $_target push origin --delete $_branch"
        fi
    fi
    log_node_state "$_repo"
    ok "$_repo shipped to origin/main"
}

cmd_commit() {
    _repo="${1:-}"
    _message="${2:-}"
    { [ -z "$_repo" ] || [ -z "$_message" ] || [ "$#" -lt 3 ]; } \
        && die "usage: ut commit <repo> <message> <path...>"
    _target="$(repo_dir "$_repo")"
    [ -e "$_target/.git" ] || die "$_repo not cloned at $_target"
    _branch="$(git -C "$_target" symbolic-ref --quiet --short HEAD)" \
        || die "cannot determine current branch"
    [ "$_branch" != "main" ] && [ "$_branch" != "master" ] \
        || die "refusing to commit directly on $_branch"
    shift 2
    git -C "$_target" add -A -- "$@" || die "staging failed"
    if git -C "$_target" show-ref --verify --quiet "refs/heads/$_branch"; then
        git -C "$_target" diff --cached --quiet && die "no staged changes to commit"
    else
        _staged=$(git -C "$_target" status --short -- "$@")
        [ -n "$_staged" ] || die "no staged changes to commit"
    fi
    git -C "$_target" commit -m "$_message" || die "commit failed"
    ok "$_repo committed on $_branch"
}

cmd_branch() {
    _repo="${1:-}"; _name="${2:-}"
    { [ -z "$_repo" ] || [ -z "$_name" ]; } && die "usage: ut branch <repo> <name>"
    grep -q "^$_repo	" "$TSV" || die "$_repo not found in repos.tsv"
    _target="$(repo_dir "$_repo")"
    [ -e "$_target/.git" ] || die "$_repo not cloned at $_target"

    _stashed=0
    _stash_restored=0
    _restore_stash_on_exit() {
        [ "$_stashed" -eq 1 ] && [ "$_stash_restored" -eq 0 ] || return 0
        err "ut branch aborted — restoring stashed changes"
        if git -C "$_target" stash pop; then
            _stash_restored=1
            ok "stash restored after abort"
        else
            err "stash pop conflict — resolve manually:"
            err "  git -C $_target stash list"
            err "  git -C $_target stash pop"
        fi
    }
    trap '_restore_stash_on_exit' EXIT
    if [ -n "$(git -C "$_target" status --short 2>/dev/null)" ]; then
        _stash_msg="ut-branch-autostash-$(date +%s)"
        git -C "$_target" stash push -m "$_stash_msg" || die "stash failed"
        _stashed=1
        ok "stashed local changes: $_stash_msg"
    fi

    _cur_branch=$(git -C "$_target" branch --show-current 2>/dev/null || echo main)
    # If the current branch only exists locally (typical after a prior
    # `ut branch` that committed but never shipped), pulling it from origin
    # fails -- origin has no such ref. In that case rebase against
    # origin/main, which is the base every new branch starts from.
    if git -C "$_target" rev-parse --verify "origin/$_cur_branch" >/dev/null 2>&1; then
        _base_ref="$_cur_branch"
    else
        _base_ref="main"
        info "origin/$_cur_branch not found -- rebasing against origin/main"
    fi
    git -C "$_target" fetch --quiet origin || true
    check_stale "$_repo"
    if ! git -C "$_target" pull --rebase origin "$_base_ref"; then
        die "pull --rebase failed on $_repo"
    fi
    log_node_state "$_repo"
    ok "pulled $_base_ref"
    git -C "$_target" checkout -b "$_name" || die "checkout -b failed"
    ok "on branch $_name"

    if [ "$_stashed" -eq 1 ]; then
        _stash_restored=1   # claim responsibility: trap must not retry after this
        if git -C "$_target" stash pop; then
            ok "stash restored"
        else
            err "stash pop conflict -- resolve manually:"
            err "  git -C $_target stash list"
            err "  git -C $_target stash pop"
            exit 1
        fi
    fi

    ok "OK  on branch $_name"
}
