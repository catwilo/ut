#!/usr/bin/env bats
load helpers

setup() {
    setup_env
    _seed_tsv project core d active
    local path
    path=$(_seed_clone project)
    export REMOTE="$BATS_TEST_TMPDIR/origin.git"
    git init -q --bare "$REMOTE"
    git -C "$path" remote add origin "$REMOTE"
    git -C "$path" push -q -u origin main
    export MACHINE_SEED="$BATS_TEST_TMPDIR/seed"
    printf 'node-one\n' > "$MACHINE_SEED"
    . "$LIB_UT/identity.sh"
    export NINA_CALLS="$BATS_TEST_TMPDIR/nina-calls"
    nina() {
        printf '%s\n' "$*" >> "$NINA_CALLS"
        case "$1 $2" in
            "status --with-id") printf 'node-one-alias 10.0.0.2 u 22 computador debian node_id=%s\n' "${NINA_TEST_ID:-$(cat "$MACHINE_SEED")}" ;;
            "identity alias") local calls; calls=$(cat "$NINA_ALIAS_CALLS"); printf '%s\n' "$((${calls:-0} + 1))" > "$NINA_ALIAS_CALLS"; awk -v id="$3" 'BEGIN { RS=""; FS="\n" } { alias=""; owner=""; for (i=1;i<=NF;i++) { if (index($i,"alias: ")==1) alias=substr($i,8); if (index($i,"node_id: ")==1) owner=substr($i,10) } if (owner==id) { print alias; exit } }' "$NODES_DB" ;;
        esac
    }
    export -f nina
    . "$LIB_UT/lock.sh"
    # Portable node identity independent of /etc/machine-id on Debian.
    node_id() { cat "$MACHINE_SEED"; }
    node_alias() { printf 'node-one-alias\n'; }
    export -f node_id
    export NODES_DB="$BATS_TEST_TMPDIR/nodes.db"
    export NINA_ALIAS_CALLS="$BATS_TEST_TMPDIR/nina-alias.calls"
    : > "$NINA_ALIAS_CALLS"
    printf "node_id: node-one\nalias: node-one-alias\n\nnode_id: first\nalias: first\n\nnode_id: second\nalias: second\n\nnode_id: %s\nalias: node-one-alias\n" "$(sha256sum /etc/machine-id | cut -c1-16)" > "$NODES_DB"
    export -f node_alias
}

_ut() { bash "$UT_BIN" "$@"; }
_other_node() { printf 'node-two\n' > "$MACHINE_SEED"; }

@test "lock with no arguments reports an empty list without reserving a repo" {
    run _ut lock
    [ "$status" -eq 0 ]
    [[ "$output" == *'no locked repos'* ]]
    [ -z "$(git ls-remote --refs "$REMOTE" "$UT_LOCK_REF")" ]
}

@test "lock with no arguments lists only locked repos, including uncloned archived repos" {
    _ut lock project repair
    _seed_tsv archived-lock core d archived
    local archived_origin="$TMPDIR/archived.git"
    git clone -q --bare "$REMOTE" "$archived_origin"
    git config --global url."$archived_origin".insteadOf git@github.com:u/archived-lock.git
    _seed_tsv not-locked core d active
    printf 'node_id: other\nalias: other\n' > "$NODES_DB"
    : > "$NINA_ALIAS_CALLS"
    local unlocked_origin="$TMPDIR/unlocked.git"
    git init -q --bare "$unlocked_origin"
    git config --global url."$unlocked_origin".insteadOf git@github.com:u/not-locked.git

    run _ut lock
    [ "$status" -eq 0 ]
    [[ "$output" == *'GitHub GraphQL lock lookup unavailable; falling back to live Git scan (slower)'* ]]
    [[ "$output" == *'[LOCKED] archived-lock owner=node-one-alias reason=repair'* ]]
    [[ "$output" == *'[LOCKED] project owner=node-one-alias reason=repair'* ]]
    [ ! -s "$NINA_ALIAS_CALLS" ]
    [ ! -e "$UNIX_TOOLKIT_TOOLS/archived-lock" ]
}

@test "lock list uses GraphQL first and reports owner alias and reason" {
    _ut lock project repair
    gh() {
        [[ "$1" == api && "$2" == graphql ]]
        printf '%s\n' '{"data":{"r0":{"ref":{"target":{"__typename":"Tag","message":"owner=node-one\nowner_alias=node-one-alias\nreason=repair"}}}}}'
    }
    export -f gh
    run _ut lock
    [ "$status" -eq 0 ]
    [[ "$output" == *'[LOCKED] project owner=node-one-alias reason=repair'* ]]
    [[ "$output" != *'falling back'* ]]
}

@test "lock list does not start Nina for legacy aliases" {
    _ut lock project repair
    local path="$UNIX_TOOLKIT_TOOLS/project" old_oid head object now
    old_oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")
    head=$(git -C "$path" rev-parse HEAD)
    now=$(date +%s)
    object=$(printf 'object %s\ntype commit\ntag ut-work-lock\ntagger ut <ut@localhost> %s +0000\n\nowner=node-one\ncreated=2026-12-03T00:00:00Z\nreason=legacy\nnonce=test\n' "$head" "$now" | git -C "$path" mktag)
    git -C "$path" push "--force-with-lease=$UT_LOCK_REF:$old_oid" "$REMOTE" "$object:$UT_LOCK_REF"
    _seed_tsv archived-lock core d archived
    git config --global url."$REMOTE".insteadOf git@github.com:u/archived-lock.git
    : > "$NINA_ALIAS_CALLS"

    run _ut lock
    [ "$status" -eq 0 ]
    [[ "$output" == *'[LOCKED] archived-lock owner=unknown node [node-one] reason=legacy'* ]]
    [[ "$output" == *'[LOCKED] project owner=unknown node [node-one] reason=legacy'* ]]
    [ ! -s "$NINA_ALIAS_CALLS" ]

    printf 'node_id: other\nalias: other\n' > "$NODES_DB"
    : > "$NINA_ALIAS_CALLS"
    run _ut lock
    [ "$status" -eq 0 ]
    [[ "$output" == *'[LOCKED] archived-lock owner=unknown node [node-one] reason=legacy'* ]]
    [[ "$output" == *'[LOCKED] project owner=unknown node [node-one] reason=legacy'* ]]
    [ ! -s "$NINA_ALIAS_CALLS" ]
}

@test "lock with no arguments reports a partial result when an origin is unavailable" {
    _ut lock project repair
    _seed_tsv offline core d active
    git config --global url."$TMPDIR/unavailable.git".insteadOf git@github.com:u/offline.git

    run _ut lock
    [ "$status" -eq 1 ]
    [[ "$output" == *'[LOCKED] project'* ]]
    [[ "$output" == *'offline: cannot verify remote lock'* ]]
    [[ "$output" == *'lock list incomplete'* ]]
}

@test "lock: shared state includes owner, reason and date, leaves tree and index unchanged" {
    local before after
    before=$(git -C "$UNIX_TOOLKIT_TOOLS/project" rev-parse HEAD)
    run cmd_lock project 'investigate broken Alt+G'
    [ "$status" -eq 0 ]
    run cmd_lock --status project
    [ "$status" -eq 0 ]
    [[ "$output" == *'reason=investigate broken Alt+G'* ]]
    [[ "$output" == *'created='* ]]
    [[ "$output" == *"owner="* ]]
    [[ "$output" == *"owner=node-one-alias"* ]]
    [[ "$output" == *"owner_node=local"* ]]
    _other_node
    run cmd_lock --status project
    [ "$status" -eq 0 ]
    [[ "$output" == *"owner_node=remote"* ]]
    printf "node-one\n" > "$MACHINE_SEED"
    after=$(git -C "$UNIX_TOOLKIT_TOOLS/project" rev-parse HEAD)
    [ "$before" = "$after" ]
    [ -z "$(git -C "$UNIX_TOOLKIT_TOOLS/project" status --porcelain)" ]
}

@test "lock: Nina resolves reservation owner by current registry" {
    run cmd_lock project repair
    [ "$status" -eq 0 ]
    [[ "$output" == *"locked by node-one-alias"* ]]
    printf "alias: other\nnode_id: node-two\n\nnode_id: node-one\nalias: db1\n" > "$NODES_DB"
    run cmd_lock --status project
    [ "$status" -eq 0 ]
    [[ "$output" == *"owner=db1"* ]]
    [[ "$output" != *"node-one"* ]]
    _other_node
    run cmd_lock project repair
    [ "$status" -eq 1 ]
    [[ "$output" == *"owner=db1"* ]]
}

@test "lock: another node cannot acquire or unlock; owner can repeat and release" {
    cmd_lock project repair
    local oid
    oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")
    cmd_lock project repair
    [ "$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")" = "$oid" ]
    _other_node
    run cmd_lock project other
    [ "$status" -ne 0 ]
    run cmd_unlock project
    [ "$status" -ne 0 ]
    printf 'node-one\n' > "$MACHINE_SEED"
    cmd_unlock project
    [ -z "$(git ls-remote --refs "$REMOTE" "$UT_LOCK_REF")" ]
}

@test "lock: CLI blocks foreign branch, commit, ship, sync, push, run and registry operations before mutation" {
    cmd_lock project repair
    # Simulate a different Nina identity for the CLI process.
    export NINA_TEST_ID=other
    local head
    head=$(git -C "$UNIX_TOOLKIT_TOOLS/project" rev-parse HEAD)
    for action in 'branch project fix/test' 'commit project message README.md' 'ship project' 'sync project' 'push project' 'unclone project' 'pause project' 'delete project' 'rename project renamed'; do
        read -ra args <<< "$action"
        run _ut "${args[@]}"
        [ "$status" -ne 0 ]
        [[ "$output" == *blocked* ]]
    done
    run _ut run 'touch sentinel' project
    [ "$status" -ne 0 ]
    [[ "$output" == *blocked* ]]
    [ ! -e "$UNIX_TOOLKIT_TOOLS/project/sentinel" ]
    [ "$(git -C "$UNIX_TOOLKIT_TOOLS/project" rev-parse HEAD)" = "$head" ]
    grep -q $'project\tcore\td\tactive' "$TSV"
}

@test "lock: owner can distribute under the reservation; other nodes remain blocked" {
    cmd_lock project repair
    run _lock_guard_path project "$UNIX_TOOLKIT_TOOLS/project"
    [ "$status" -eq 0 ]
    _lock_guard_path project "$UNIX_TOOLKIT_TOOLS/project" distribute
    [ -n "$UT_DISTRIBUTE_LOCK_OID" ]
    _other_node
    run _lock_guard_path project "$UNIX_TOOLKIT_TOOLS/project" distribute
    [ "$status" -ne 0 ]
    [[ "$output" == *blocked* ]]
}

@test "lock: scoped reservations block whole-repository mutations and distribution" {
    cmd_lock project repair
    local path="$UNIX_TOOLKIT_TOOLS/project" oid
    oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")
    git -C "$path" push "$REMOTE" "$oid:$UT_LOCK_REF-path-test"
    run _lock_guard_path project "$path"
    [ "$status" -ne 0 ]
    [[ "$output" == *'blocked by path-scoped reservation'* ]]
    run _lock_guard_path project "$path" distribute
    [ "$status" -ne 0 ]
    run _lock_guard_remote project "$REMOTE"
    [ "$status" -ne 0 ]
    git -C "$path" push "$REMOTE" ":$UT_LOCK_REF"
    run cmd_lock project repair
    [ "$status" -ne 0 ]
    [[ "$output" == *'blocked by path-scoped reservation'* ]]
}

@test "lock: unreachable origin fails closed while local reads remain available" {
    git -C "$UNIX_TOOLKIT_TOOLS/project" remote set-url origin "$REMOTE-missing"
    run _ut branch project fix/test
    [ "$status" -ne 0 ]
    [[ "$output" == *'cannot verify remote lock'* ]]
    run _ut diff project
    [ "$status" -eq 0 ]
    run _ut path project
    [ "$status" -eq 0 ]
}

@test "lock: forced recovery requires exact current lock id" {
    cmd_lock project repair
    _other_node
    run cmd_unlock project --force wrong
    [ "$status" -ne 0 ]
    local oid
    oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")
    cmd_unlock project --force "$oid"
    [ -z "$(git ls-remote --refs "$REMOTE" "$UT_LOCK_REF")" ]
}

@test "lock: competing creates have one winner and cannot replace the tag" {
    # Independent processes/nodes racing against the same bare remote.
    (node_id() { echo first; }; cmd_lock project first) > "$TMPDIR/first.log" 2>&1 &
    first=$!
    (node_id() { echo second; }; cmd_lock project second) > "$TMPDIR/second.log" 2>&1 &
    second=$!
    wins=0
    if wait "$first"; then wins=$((wins+1)); fi
    if wait "$second"; then wins=$((wins+1)); fi
    [ "$wins" -eq 1 ]
    _lock_read "$UNIX_TOOLKIT_TOOLS/project" "$REMOTE"
    [[ "$(_lock_owner)" == first || "$(_lock_owner)" == second ]]
}

@test "lock: real CLI owner can branch, commit and ship without releasing reservation" {
    _ut lock project repair
    run _ut branch project fix/owner
    [ "$status" -eq 0 ]
    printf 'changed\n' > "$UNIX_TOOLKIT_TOOLS/project/README.md"
    run _ut commit project 'fix: repair' README.md
    [ "$status" -eq 0 ]
    run _ut ship project
    [ "$status" -eq 0 ]
    [ -n "$(git ls-remote --refs "$REMOTE" "$UT_LOCK_REF")" ]
    run _ut unlock project
    [ "$status" -eq 0 ]
}


@test "ship blocks when another branch remains unmerged" {
    local project="$UNIX_TOOLKIT_TOOLS/project"
    git -C "$project" switch -c feature-current
    printf 'current\\n' > "$project/current.txt"
    git -C "$project" add current.txt
    git -C "$project" commit -qm current
    git -C "$project" switch main
    git -C "$project" switch -c feature-orphan
    printf 'orphan\\n' > "$project/orphan.txt"
    git -C "$project" add orphan.txt
    git -C "$project" commit -qm orphan
    git -C "$project" switch feature-current
    run _ut ship project
    [ "$status" -ne 0 ]
    [[ "$output" == *"feature-orphan"* ]]
    [[ "$(git -C "$project" branch --show-current)" == feature-current ]]
    [ "$(git --git-dir="$REMOTE" rev-parse main)" = "$(git -C "$project" rev-parse main)" ]
}

@test "ship preserves integrated history when origin main is already included" {
    local project="$UNIX_TOOLKIT_TOOLS/project" side merged
    git -C "$project" switch -c side
    printf 'side\n' > "$project/side.txt"
    git -C "$project" add side.txt
    git -C "$project" commit -m side
    side=$(git -C "$project" rev-parse HEAD)
    git -C "$project" switch -c integration main
    printf 'integration\n' > "$project/README.md"
    git -C "$project" add README.md
    git -C "$project" commit -m integration
    git -C "$project" merge --no-ff side -m "integrate side"
    printf 'resolved\n' > "$project/README.md"
    git -C "$project" add README.md
    git -C "$project" commit --amend --no-edit
    merged=$(git -C "$project" rev-parse HEAD)
    git -C "$project" branch -d side
    run _ut ship project
    [ "$status" -eq 0 ]
    [ "$(git --git-dir="$REMOTE" rev-parse main)" = "$merged" ]
    git --git-dir="$REMOTE" merge-base --is-ancestor "$side" main
}

@test "lock: entire bulk scope checked before running on an unlocked repo" {
    _seed_tsv other core d active
    _seed_clone other >/dev/null
    cmd_lock project repair
    export NINA_TEST_ID=other
    run _ut run 'touch sentinel' other,project
    [ "$status" -ne 0 ]
    [ ! -e "$UNIX_TOOLKIT_TOOLS/other/sentinel" ]
    [ ! -e "$UNIX_TOOLKIT_TOOLS/project/sentinel" ]
}

@test "lock: remote worker accepts only the exact owner lock ID before pull or install" {
    . "$LIB_UT/distribute.sh"
    # A remote worker launched earlier must recheck the authority itself.
    cmd_lock project repair
    printf 'echo ran > "$HOME/installer-ran"\n' > "$UNIX_TOOLKIT_TOOLS/project/install.sh"
    local project="$UNIX_TOOLKIT_TOOLS/project"
    git -C "$project" add install.sh
    git -C "$project" commit -qm 'add installer'
    git -C "$project" push -q origin main
    export TEST_SYNC_CORE="$REPO/../sync-core"
    # Emulate remote ut path; the generated worker only needs path here.
    cat > "$BIN/ut" <<'STUB'
#!/usr/bin/env bash
[ "$1" = path ] || exit 1
case "$2" in
    project) printf '%s/project\n' "$UNIX_TOOLKIT_TOOLS" ;;
    sync-core) printf '%s\n' "$TEST_SYNC_CORE" ;;
    *) exit 1 ;;
esac
STUB
    chmod +x "$BIN/ut"
    local worker lock_oid expected
    expected=$(git -C "$project" rev-parse HEAD)
    lock_oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF")
    worker=$(_distribute_remote_cmd project 1 "$expected" "different-lock-id")
    run bash -c "$worker"
    [ "$status" -ne 0 ]
    [[ "$output" == *'repo lock changed'* ]]
    [ ! -e "$HOME/installer-ran" ]
    worker=$(_distribute_remote_cmd project 1 unexpected "$lock_oid")
    run bash -c "$worker"
    [ "$status" -ne 0 ]
    [[ "$output" == *'origin/main changed'* ]]
    [ ! -e "$HOME/installer-ran" ]
    git -C "$project" push "$REMOTE" "$lock_oid:$UT_LOCK_REF-path-test"
    worker=$(_distribute_remote_cmd project 1 "$expected" "$lock_oid")
    run bash -c "$worker"
    [ "$status" -ne 0 ]
    [[ "$output" == *'repo lock changed'* ]]
    [ ! -e "$HOME/installer-ran" ]
    git -C "$project" push "$REMOTE" ":$UT_LOCK_REF-path-test"
    worker=$(_distribute_remote_cmd project 1 "$expected" "$lock_oid")
    run bash -c "$worker"
    [ "$status" -eq 0 ]
    [ -e "$HOME/installer-ran" ]
}

@test "lock: node without a clone cannot delete a remotely locked repo" {
    cmd_lock project repair
    git config --global url."$REMOTE".insteadOf git@github.com:u/project.git
    mv "$UNIX_TOOLKIT_TOOLS/project" "$TMPDIR/removed-clone"
    run _ut delete project
    [ "$status" -ne 0 ]
    [[ "$output" == *blocked* ]]
    [ -n "$(git ls-remote --refs "$REMOTE" "$UT_LOCK_REF")" ]
}

@test "lock: reservation publishes no development history or files" {
    cmd_lock project repair
    oid=$(git --git-dir="$REMOTE" rev-parse "$UT_LOCK_REF^{commit}")
    [ -z "$(git --git-dir="$REMOTE" ls-tree "$oid")" ]
    [ "$(git --git-dir="$REMOTE" rev-list --count "$oid")" -eq 1 ]
}


@test "lock preflight lets new and clone add registry rows without locking ut" {
    _lock_guard_path() {
        printf 'registry lock was checked'
        return 1
    }

    run _lock_preflight new
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    run _lock_preflight clone owner/repo
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "locked distribute reuses one Nina status for ownership and targets" {
    cmd_lock project repair
    : > "$NINA_CALLS"
    run _ut distribute project
    [ "$status" -ne 0 ]
    [[ "$output" == *'sync-core is required'* ]]
    [ "$(wc -l < "$NINA_CALLS")" -eq 1 ]
    [ "$(cat "$NINA_CALLS")" = 'status --with-id' ]
}
