#!/usr/bin/env bats
# distribute.bats -- comando remoto que arma ut distribute.

load helpers

setup() {
    setup_env
    export SYNC_CORE_DIR="$BATS_TEST_DIRNAME/../../sync-core"
    # shellcheck source=/dev/null
    . "$LIB_UT/distribute.sh"
}

@test "distribute remote cmd: exporta ~/.local/bin antes de llamar a ut" {
    run _distribute_remote_cmd myrepo 0 expected
    [ "$status" -eq 0 ]
    [[ "$output" == *'export PATH="$HOME/.local/bin:$PATH"'* ]]
    _line_path="$(printf '%s\n' "$output" | grep -n 'export PATH' | head -1 | cut -d: -f1)"
    _line_ut="$(printf '%s\n' "$output" | grep -n 'ut path' | head -1 | cut -d: -f1)"
    [ "$_line_path" -lt "$_line_ut" ]
}

@test "distribute remote cmd: con install incluye bash install.sh" {
    run _distribute_remote_cmd myrepo 1 expected
    [ "$status" -eq 0 ]
    [[ "$output" == *"bash install.sh"* ]]
}

@test "distribute remote cmd: sin install no corre install.sh" {
    run _distribute_remote_cmd myrepo 0 expected
    [ "$status" -eq 0 ]
    [[ "$output" != *"bash install.sh"* ]]
}

@test "distribute reports a clear recovery when sync-core is missing" {
    run _distribute_remote_cmd myrepo 0 expected
    [ "$status" -eq 0 ]
    [[ "$output" == *"sync-core is required but missing"* ]]
    [[ "$output" == *"rerun nodorin bootstrap or install sync-core with ut"* ]]
    [[ "$output" != *"nodorin bootstrap --tools-only"* ]]
}

@test "distribute refuses open branches before running local install" {
    local dir
    dir="$(_seed_clone blocked)"
    _seed_tsv blocked tool test active
    _reload_cache
    git -C "$dir" branch fix/pending
    printf '#!/usr/bin/env bash\n: > "$HOME/install-ran"\n' > "$dir/install.sh"

    run cmd_distribute --install blocked

    [ "$status" -ne 0 ]
    [[ "$output" == *"open branches: fix/pending"* ]]
    [[ "$output" == *"ut ship blocked"* ]]
    [ ! -e "$HOME/install-ran" ]
}

_prepare_distribution_repo() {
    local dir
    dir="$(_seed_clone demo)"
    _seed_tsv demo tool test active
    _reload_cache
    git init -q --bare "$HOME/origin.git"
    git -C "$dir" remote add origin "$HOME/origin.git"
    printf '#!/bin/bash\n: > "$HOME/install-ran"\n' > "$dir/install.sh"
    git -C "$dir" add install.sh
    git -C "$dir" commit -qm installer
    git -C "$dir" push -q origin main
}

@test "distribution settles fixed targets before any installation" {
    _prepare_distribution_repo
    nya() {
        [[ "$UT_DISTRIBUTE_TARGETS" == *db2* ]] || return 1
        [[ "$NYA_SOURCE_CMD" == 'printenv UT_DISTRIBUTE_TARGETS' ]] || return 1
        if [[ "$*" == *"bash install.sh"* ]]; then
            [ -e "$HOME/install-ran" ] || return 1
            [ -e "$HOME/settled" ] || return 1
            : > "$HOME/remote-install"
        else
            [ ! -e "$HOME/install-ran" ] || return 1
            : > "$HOME/settled"
        fi
    }
    run _distribute_one demo 1 auto
    [ "$status" -eq 0 ]
    [ -e "$HOME/remote-install" ]
}

@test "distribution refuses to install after origin advances during settling" {
    _prepare_distribution_repo
    nya() {
        local dir="$UNIX_TOOLKIT_TOOLS/demo"
        git -C "$dir" commit --allow-empty -qm concurrent
        git -C "$dir" push -q origin main
    }
    run _distribute_one demo 1 auto
    [ "$status" -ne 0 ]
    [[ "$output" == *"changed during distribution"* ]]
    [ ! -e "$HOME/install-ran" ]
}

@test "distribution refuses abandoned staging branches before contacting nodes" {
    local dir remote
    dir="$(_seed_clone staged)"
    _seed_tsv staged tool test active
    _reload_cache
    git init -q --bare "$HOME/origin.git"
    remote="$HOME/origin.git"
    git -C "$dir" remote add origin "$remote"
    git -C "$dir" push -q -u origin main
    git -C "$dir" push origin HEAD:refs/heads/sync-staging/old/peer
    nya() { return 99; }

    run _distribute_one staged 0 auto

    [ "$status" -ne 0 ]
    [[ "$output" == *"abandoned sync-staging branches"* ]]
}

@test "distribution reads Nina inventory once for both phases" {
    _prepare_distribution_repo
    cat > "$BIN/nina" <<'FAKE_NINA'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/nina-calls"
if [ "$*" = "status --with-id" ]; then
    printf 'tx2 100.0.0.2 u 8022 celular android node_id=local-test\n'
    printf 'db2 100.0.0.3 u 22 computador debian\n'
else
    exit 9
fi
FAKE_NINA
    chmod +x "$BIN/nina"
    nya() {
        [[ "$UT_DISTRIBUTE_TARGETS" == *db2* ]]
    }
    run _distribute_one demo 1 auto
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOME/nina-calls")" -eq 1 ]
    [ "$(cat "$HOME/nina-calls")" = 'status --with-id' ]
}

@test "remote manifest uses local identity only during delivery" {
    run _distribute_remote_cmd demo 0 expected
    [ "$status" -eq 0 ]
    [[ "$output" == *'nina identity show'* ]]
    [[ "$output" != *'nina status'* ]]

    run _distribute_remote_cmd demo 1 expected
    [ "$status" -eq 0 ]
    [[ "$output" != *'nina status'* ]]
    [[ "$output" != *'nina identity show'* ]]
}
