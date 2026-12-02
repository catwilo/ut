#!/usr/bin/env bats
# distribute.bats -- comando remoto que arma ut distribute.

load helpers

setup() {
    setup_env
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
