#!/usr/bin/env bash
# Shared, explicit node reservation. The remote tag is the authority;
# creation and deletion use compare-and-swap, never a cached tracking ref.
UT_LOCK_REF=refs/tags/ut-work-lock

_lock_origin() {
    local path="$1" remotes
    remotes=$(git -C "$path" remote) || return 1
    if ! grep -qxF origin <<< "$remotes"; then return 0; fi
    git -C "$path" remote get-url origin
}

# Sets _lock_oid / _lock_body. No FETCH_HEAD or working-tree changes.
_lock_read() {
    local path="$1" url="$2" rows
    _lock_oid=''; _lock_body=''
    rows=$(git ls-remote --refs "$url" "$UT_LOCK_REF") || {
        err 'cannot verify remote lock; refusing mutation'; return 1;
    }
    _lock_oid=${rows%%$'\t'*}
    [ -n "$_lock_oid" ] || return 0
    git -C "$path" fetch --no-tags --no-write-fetch-head "$url" "$_lock_oid" || return 1
    _lock_body=$(git -C "$path" cat-file tag "$_lock_oid") || return 1
    _lock_body=${_lock_body#*$'\n\n'}
    [[ "$_lock_body" == owner=* ]] || { err 'invalid remote lock; refusing mutation'; return 1; }
}

_lock_owner() { printf '%s\n' "$_lock_body" | sed -n '1s/^owner=//p'; }
_lock_alias() { printf '%s\n' "$_lock_body" | awk -F= '$1=="owner_alias" {print $2; exit}'; }

# Resolve any registered node ID through Nina.
_lock_nina_alias() {
    nina identity alias "$1"
}

_lock_report() {
    local yellow="${Y:-}" reset="${Z:-}"
    [ -t 1 ] || { yellow=''; reset=''; }
    printf '%b[LOCKED]%b %s locked\n' "$yellow" "$reset" "$1"
    printf '  id=%s\n' "$_lock_oid"
    local alias
    alias=$(_lock_nina_alias "$(_lock_owner)")
    if [ -z "$alias" ]; then alias=$(_lock_alias); fi
    printf '  owner=%s\n' "${alias:-unknown node}"
    # Keep recovery details readable; nonce is internal acquisition data.
    printf '%s\n' "$_lock_body" | while IFS= read -r field; do
        case "$field" in created=*|reason=*) printf '  %s\n' "$field" ;; esac
    done
}

# A node without a clone must not delete/rename/edit a locked registry
# entry either. It cannot inspect the tag object, so any reservation blocks.
_lock_guard_remote() {
    local repo="$1" url="$2" rows
    rows=$(git ls-remote --refs "$url" "$UT_LOCK_REF") || {
        err 'cannot verify remote lock; refusing mutation'; return 1;
    }
    [ -z "$rows" ] || { err "$repo: blocked by remote lock $rows"; return 1; }
}

# All callers pass a resolved path. Repos without origin are local-only.
_lock_paths_overlap() {
    local left="${1%/}" right="${2%/}"
    [ "$left" = "$right" ] || [[ "$left" == "$right/"* || "$right" == "$left/"* ]]
}

_lock_guard_path() {
    local repo="$1" path="$2" mode="${3:-owner}" url refs oid body owner locked_path blocked=0
    local -a ref_rows=()
    [ -e "$path/.git" ] || return 0
    url=$(_lock_origin "$path") || { err "$repo: cannot resolve origin"; return 1; }
    [ -n "$url" ] || return 0
    refs=$(git ls-remote --refs "$url" 'refs/tags/ut-work-lock*') || {
        err 'cannot verify remote lock; refusing mutation'; return 1;
    }
    [ -n "$refs" ] || return 0
    mapfile -t ref_rows <<< "$refs"
    for row in "${ref_rows[@]}"; do
        oid=${row%%$'\t'*}
        git -C "$path" fetch --no-tags --no-write-fetch-head "$url" "$oid" || return 1
        body=$(git -C "$path" cat-file tag "$oid") || return 1
        body=${body#*$'\n\n'}
        [[ "$body" == owner=* ]] || { err 'invalid remote lock; refusing mutation'; return 1; }
        locked_path=$(printf '%s\n' "$body" | sed -n 's/^path=//p' | head -n 1)
        [ -n "$locked_path" ] || locked_path=.
        _lock_paths_overlap "$path" "$locked_path" || continue
        owner=$(printf '%s\n' "$body" | sed -n '1s/^owner=//p')
        if { [ "$mode" = owner ] || [ "$mode" = distribute ]; } && [ "$owner" = "$(node_id)" ]; then
            if [ "$mode" = distribute ]; then UT_DISTRIBUTE_LOCK_OID="$oid"; export UT_DISTRIBUTE_LOCK_OID; fi
            continue
        fi
        _lock_oid=$oid _lock_body=$body
        _lock_report "$repo" >&2
        err "$repo: blocked by overlapping lock at $locked_path"
        blocked=1
    done
    [ "$blocked" -eq 0 ]
}

# Report only matching refs. The per-repo status command reads tag metadata.
_lock_list_repo() {
    local repo="$1" path url rows oid body owner alias reason
    local -a git_cmd
    path=$(repo_dir "$repo") || return 1
    if [ -e "$path/.git" ]; then
        url=$(_lock_origin "$path") || { err "$repo: cannot resolve origin"; return 1; }
        [ -n "$url" ] || return 0
        git_cmd=(git -C "$path")
    else
        url=$(repo_url "$repo") || return 1
        git_cmd=(git --git-dir="$UT_LOCK_CACHE")
    fi
    rows=$("${git_cmd[@]}" ls-remote --refs -- "$url" "$UT_LOCK_REF") || {
        err "$repo: cannot verify remote lock"
        return 1
    }
    [ -n "$rows" ] || return 0
    oid=${rows%%$'\t'*}
    "${git_cmd[@]}" fetch --no-tags --no-write-fetch-head "$url" "$oid" || {
        err "$repo: cannot read remote lock"
        return 1
    }
    body=$("${git_cmd[@]}" cat-file tag "$oid") || {
        err "$repo: cannot read remote lock"
        return 1
    }
    body=${body#*$'\n\n'}
    [[ "$body" == owner=* ]] || {
        err "$repo: invalid remote lock"
        return 1
    }
    owner=$(printf '%s\n' "$body" | sed -n '1s/^owner=//p')
    alias=$(printf '%s\n' "$body" | awk -F= '$1=="owner_alias" {print $2; exit}')
    reason=$(printf '%s\n' "$body" | awk -F= '$1=="reason" {sub(/^[^=]*=/, ""); print; exit}')
    alias=$(printf '%s' "$alias" | tr '\t\r\n' '   ')
    reason=$(printf '%s' "${reason:-unspecified}" | tr '\t\r\n' '   ')
    printf '%s\001%s\001%s\001%s\n' "$repo" "$owner" "$alias" "$reason"
}

# _lock_list_graphql -- fetch all lock tag messages in one GitHub API call.
# Output uses the same record format as _lock_list_repo. Any API/response
# failure returns non-zero so the caller can use the authoritative Git path.
_lock_list_graphql() {
    command -v gh >/dev/null 2>&1 || return 1
    command -v jq >/dev/null 2>&1 || return 1
    local repo owner index=0 query response repos_json
    local -a repos=()
    while IFS=$'\t' read -r repo _tags _desc state owner; do
        [ -n "$repo" ] || continue
        owner=$(awk -F '\t' -v r="$repo" '$1==r {print $5; exit}' "$TSV")
        owner=${owner:-$GITHUB_USER}
        repos+=("$repo")
        query+="r${index}: repository(owner:\"${owner}\",name:\"${repo}\") { ref(qualifiedName:\"${UT_LOCK_REF}\") { target { __typename ... on Tag { message } } } } "
        index=$((index + 1))
    done < <(tail -n +2 "$TSV")
    [ "$index" -gt 0 ] || return 0
    response=$(gh api graphql -f query="query { ${query} }") || return 1
    [ -n "$response" ] || return 1
    repos_json=$(printf '%s\n' "${repos[@]}" | jq -Rsc 'split("\n")[:-1]') || return 1
    printf '%s' "$response" | jq -r --argjson repos "$repos_json" '
        def field($body; $name):
            [$body | split("\n")[] | select(startswith($name + "=")) | .[($name|length)+1:]][0] // "";
        if ((.errors // []) | length) > 0 or (.data | type) != "object" then error("GraphQL errors") else . end
        | .data as $data
        | if ($data | length) != ($repos | length) then error("incomplete GraphQL response") else . end
        | [range(0; $repos|length) as $i
            | ($data["r" + ($i|tostring)]) as $entry
            | if $entry == null then error("missing repository")
              elif $entry.ref == null then empty
              elif $entry.ref.target == null or $entry.ref.target.__typename != "Tag" then error("invalid lock tag")
              else $entry.ref.target.message as $body
                | field($body; "owner") as $owner
                | field($body; "reason") as $reason
                | if $owner == "" then error("lock has no owner") else [
                    $repos[$i], $owner, field($body; "owner_alias"), (if $reason == "" then "unspecified" else $reason end)
                  ] | map(gsub("[\t\r\n\u0001]"; " ")) | join("\u0001") end
              end]
        | .[]
    ' || return 1
}

_lock_list() {
    local names results rc=0 fallback=0
    names=$(repos_all) || return 1
    _ut_tsv_load
    if results=$(_lock_list_graphql); then
        :
    else
        fallback=1
        warn "GitHub GraphQL lock lookup unavailable; falling back to live Git scan (slower)"
    UT_LOCK_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/ut/lock-objects.git"
    if [ ! -d "$UT_LOCK_CACHE/objects" ]; then
        mkdir -p "$(dirname "$UT_LOCK_CACHE")" || return 1
        git init --bare --quiet "$UT_LOCK_CACHE" || return 1
    fi
    export UT_LOCK_CACHE
    results=$(
        local repo pid failed=0
        local -a pids=()
        while IFS= read -r repo; do
            [ -n "$repo" ] || continue
            if [ "${#pids[@]}" -eq 16 ]; then
                wait "${pids[0]}" || failed=1
                pids=("${pids[@]:1}")
            fi
            _lock_list_repo "$repo" &
            pids+=("$!")
        done <<< "$names"
        for pid in "${pids[@]}"; do
            wait "$pid" || failed=1
        done
        exit "$failed"
    ) || rc=$?
    fi

    local display='' repo owner alias reason
    while IFS=$'\001' read -r repo owner alias reason; do
        [ -n "$repo" ] || continue
        alias=$(printf '%s' "${alias:-unknown node [${owner:-unknown id}]}" | tr '\t\r\n' '   ')
        display+=$(printf '[LOCKED] %s owner=%s reason=%s' "$repo" "$alias" "$reason")
        display+=$'\n'
    done <<< "$results"
    if [ -n "$display" ]; then
        printf '%s' "$display" | LC_ALL=C sort
    elif [ "$rc" -eq 0 ]; then
        ok "no locked repos"
    fi
    [ "$fallback" -eq 1 ] && [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 0 ] || warn "lock list incomplete"
    return "$rc"
}

cmd_lock() {
    if [ "$#" -eq 0 ]; then
        _lock_list
        return
    fi
    local mode=acquire repo path url owner object head tree now reason
    case "${1:-}" in
        --status) mode=status; shift ;;
        --check) mode=check; shift ;;
    esac
    repo="${1:-}"
    [ -n "$repo" ] || die 'usage: ut lock [--status|--check] <repo> [reason]'
    shift
    path=$(repo_dir "$repo")
    [ -e "$path/.git" ] || die "$repo not cloned at $path"
    url=$(_lock_origin "$path") || return 1
    [ -n "$url" ] || die "$repo has no origin; shared lock requires a remote"
    if [ "$mode" = check ]; then _lock_guard_path "$repo" "$path"; return; fi
    _lock_read "$path" "$url" || return 1
    if [ "$mode" = status ]; then
        if [ -n "$_lock_oid" ]; then _lock_report "$repo"; else ok "$repo unlocked"; fi
        return 0
    fi
    owner=$(node_id)
    local owner_alias
    owner_alias=$(_lock_nina_alias "$owner")
    [ -n "$owner" ] || die 'cannot resolve node identity'
    if [ -n "$_lock_oid" ]; then
        _lock_report "$repo"
        [ "$(_lock_owner)" = "$owner" ] || return 1
        return 0
    fi
    [ -n "$owner_alias" ] || { err "Nina alias unavailable for this node; refusing lock"; return 1; }
    reason="${*:-investigation/fix}"
    now=$(date +%s)
    # Publish metadata only: never expose an unpushed development commit.
    tree=$(git -C "$path" mktree < /dev/null) || return 1
    head=$(git -C "$path" -c user.name=ut -c user.email=ut@localhost \
        commit-tree "$tree" -m "ut lock reservation") || return 1
    object=$(printf 'object %s\ntype commit\ntag ut-work-lock\ntagger ut <ut@localhost> %s +0000\n\nowner=%s\nowner_alias=%s\ncreated=%s\nreason=%s\nnonce=%s\n' \
        "$head" "$now" "$owner" "$owner_alias" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$reason" "$(_gen_uuid)" | git -C "$path" mktag) || return 1
    # Empty expected value means the ref MUST NOT already exist.
    git -C "$path" push "--force-with-lease=$UT_LOCK_REF:" "$url" "$object:$UT_LOCK_REF" || {
        err "$repo: lock acquisition rejected; inspect with 'ut lock --status $repo'"; return 1;
    }
    ok "$repo locked by ${owner_alias:-unknown node}: $reason"
}

cmd_unlock() {
    local repo="${1:-}" path url force="${2:-}" expected="${3:-}"
    [ -n "$repo" ] || die 'usage: ut unlock <repo> [--force <lock-id>]'
    if [ "$#" -gt 1 ]; then
        [ "$#" -eq 3 ] && [ "$force" = --force ] && [ -n "$expected" ] \
            || die 'usage: ut unlock <repo> [--force <lock-id>]'
    fi
    path=$(repo_dir "$repo")
    [ -e "$path/.git" ] || die "$repo not cloned at $path"
    url=$(_lock_origin "$path") || return 1
    [ -n "$url" ] || die "$repo has no origin"
    _lock_read "$path" "$url" || return 1
    [ -n "$_lock_oid" ] || { ok "$repo already unlocked"; return 0; }
    if [ "$force" = --force ]; then
        [ "$expected" = "$_lock_oid" ] || die 'lock-id changed; inspect current lock before recovery'
    else
        [ "$(_lock_owner)" = "$(node_id)" ] || { _lock_report "$repo" >&2; die 'only the owner node can unlock'; }
    fi
    _unlock_check_remote_branches "$repo" || return 1
    git -C "$path" push "--force-with-lease=$UT_LOCK_REF:$_lock_oid" "$url" ":$UT_LOCK_REF" || return 1
    ok "$repo unlocked"
}

_unlock_check_remote_branches() {
    local repo="$1" aliases alias result failed=0 remote_command quoted_repo run_dir log_path detail
    aliases="$(nina status --remote-only 2>/dev/null | awk 'NF >= 4 && $1 !~ /^\[/ {print $1}')" || {
        err "$repo: cannot check remote branches; lock remains"
        return 1
    }
    [ -n "$aliases" ] || return 0
    printf -v quoted_repo '%q' "$repo"
    remote_command="rpath=\$(ut path $quoted_repo) && [ -d \"\$rpath/.git\" ] || { echo 'repository clone missing' >&2; exit 1; }; branch=\$(git -C \"\$rpath\" branch --show-current) || exit 1; [ \"\$branch\" = main ] || { echo \"checked out on \$branch, expected main\" >&2; exit 1; }"
    while IFS= read -r alias; do
        [ -n "$alias" ] || continue
        if ! result="$(nya -m quiet "$alias" -- "$remote_command" 2>&1)"; then
            err "$repo: cannot unlock; $alias is not ready (lock remains)"
            run_dir="$(printf '%s\n' "$result" | sed -n 's/.*logs: //p' | tail -n 1)"
            log_path="${run_dir%)}"
            if [ -n "$log_path" ] && [ -r "$log_path/$alias.log" ]; then
                detail="$(tr '\r' '\n' < "$log_path/$alias.log" | tail -n 8 | sed '/^[[:space:]]*$/d')"
                [ -z "$detail" ] || while IFS= read -r line; do err "  $line"; done <<< "$detail"
            elif [ -n "$result" ]; then
                err "  $result"
            fi
            failed=1
        fi
    done <<< "$aliases"
    [ "$failed" -eq 0 ]
}

# Preflight the entire write scope before any self-update, autostash,
# install, fan-out, registry edit, or arbitrary command is started.
_lock_preflight() {
    local command="$1" repo mode=owner scope='' path self=0 registry=0 directory
    shift
    case "$command" in
        branch|commit|ship|unclone|untrack|rm|remove|tag|pause|resume|archive|delete|rename)
            scope="${1:-}"
            ;;
        distribute)
            mode=distribute
            while [ "$#" -gt 0 ]; do
                case "$1" in --install|-i|--mix|--quiet|--panes) shift ;; *) break ;; esac
            done
            scope="${1:-}"
            ;;
        sync|push)
            self=1
            scope=$(repos_for_target "${1:-}") || return 1
            ;;
        run)
            scope=$(repos_for_target "${2:-}") || return 1
            ;;
        clone|new)
            # Clones are read-only and registry additions merge by row name
            # during _tsv_publish, so these operations stay lock-free.
            return 0
            ;;
        reconcile)
            _lock_guard_path ut "$(dirname "$TSV")" || return 1
            for directory in "$DST"/*/; do
                [ -e "$directory/.git" ] || continue
                repo=$(basename "$directory")
                _registry_has "$repo" && continue
                _lock_guard_path "$repo" "$directory" || return 1
            done
            return 0
            ;;
        *) return 0 ;;
    esac
    case "$command" in
        untrack|rm|remove|tag|pause|resume|archive|delete|rename)
            registry=1 ;;
    esac
    while IFS= read -r repo; do
        [ -n "$repo" ] || continue
        path=$(repo_dir "$repo") || return 1
        if [ -e "$path/.git" ]; then
            _lock_guard_path "$repo" "$path" "$mode" || return 1
        else
            case "$command" in
                delete|rename|tag|pause|resume|archive|untrack|rm)
                    _lock_guard_remote "$repo" "$(repo_url "$repo")" || return 1 ;;
            esac
        fi
    done <<< "$scope"
    if [ "$registry" = 1 ]; then
        _lock_guard_path ut "$(dirname "$TSV")" || return 1
    fi
    if [ "$self" = 1 ]; then
        _lock_guard_path ut "$(dirname "$LIB_UT")" || return 1
    fi
}
