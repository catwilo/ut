#!/usr/bin/env bats
# distribute.bats -- comando remoto que arma ut distribute.

load helpers

setup() {
    setup_env
    # shellcheck source=/dev/null
    . "$LIB_UT/distribute.sh"
}

@test "distribute remote cmd: exporta ~/.local/bin antes de llamar a ut" {
    run _distribute_remote_cmd myrepo 0
    [ "$status" -eq 0 ]
    [[ "$output" == *'export PATH="$HOME/.local/bin:$PATH"'* ]]
    _line_path="$(printf '%s\n' "$output" | grep -n 'export PATH' | head -1 | cut -d: -f1)"
    _line_ut="$(printf '%s\n' "$output" | grep -n 'ut path' | head -1 | cut -d: -f1)"
    [ "$_line_path" -lt "$_line_ut" ]
}

@test "distribute remote cmd: con install incluye bash install.sh" {
    run _distribute_remote_cmd myrepo 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"bash install.sh"* ]]
}

@test "distribute remote cmd: sin install no corre install.sh" {
    run _distribute_remote_cmd myrepo 0
    [ "$status" -eq 0 ]
    [[ "$output" != *"bash install.sh"* ]]
}
