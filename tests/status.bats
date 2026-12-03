#!/usr/bin/env bats
# status.bats -- local-first status and explicit live refresh.

load helpers

setup() { setup_env; }

_install_command_loggers() {
    local real_git
    real_git="$(command -v git)"
    cat > "$BIN/git" <<EOF_GIT
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$HOME/git.calls"
exec "$real_git" "\$@"
EOF_GIT
    chmod +x "$BIN/git"
    cat > "$BIN/nina" <<'EOF_NINA'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/nina.calls"
if [[ "$*" == "status --remote-only" ]]; then
    printf 'tx2 100.0.0.2 u 8022 celular android\n'
fi
EOF_NINA
    chmod +x "$BIN/nina"
    cat > "$BIN/nya" <<'EOF_NYA'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/nya.calls"
printf '[%s]\n' "$3"
EOF_NYA
    chmod +x "$BIN/nya"
    cat > "$BIN/gh" <<'EOF_GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/gh.calls"
case "$1" in
    auth) exit 0 ;;
    api) printf 'repo\n' ;;
esac
EOF_GH
    chmod +x "$BIN/gh"
}

@test "status default reads cached state without network or task sync" {
    _seed_tsv repo core test active
    local_repo="$(_seed_clone repo)"
    printf 'repo\tdeadbeef\t1\n' > "$HOME/.tasks/.ut-nodes/db2.tsv"
    _install_command_loggers

    run bash "$UT_BIN" status repo

    [ "$status" -eq 0 ]
    [[ "$output" == *"local snapshot only"* ]]
    [[ "$output" == *"repo  clean (cached refs)"* ]]
    ! grep -Eq '(^| )fetch( |$)|(^| )pull( |$)' "$HOME/git.calls"
    [ ! -e "$HOME/nina.calls" ]
    [ ! -e "$HOME/nya.calls" ]
    [ ! -e "$HOME/gh.calls" ]
}

@test "status refresh fetches origin and probes active nodes only" {
    _seed_tsv repo core test active
    local_repo="$(_seed_clone repo)"
    local origin="$BATS_TEST_TMPDIR/origin.git"
    git init --bare -q "$origin"
    git -C "$local_repo" remote add origin "$origin"
    git -C "$local_repo" push -q -u origin main
    printf 'repo\tdeadbeef\t1\n' > "$HOME/.tasks/.ut-nodes/tx2.tsv"
    printf 'repo\tdeadbeef\t1\n' > "$HOME/.tasks/.ut-nodes/db2.tsv"
    _install_command_loggers

    run bash "$UT_BIN" status --refresh repo

    [ "$status" -eq 0 ]
    grep -Eq 'fetch .*origin' "$HOME/git.calls"
    grep -q 'tx2' "$HOME/nya.calls"
    ! grep -q 'db2' "$HOME/nya.calls"
    grep -q 'api --paginate' "$HOME/gh.calls"
}

@test "status groups missing local clones and does not fetch them" {
    _seed_tsv missing core test active
    _install_command_loggers

    run bash "$UT_BIN" status missing

    [ "$status" -eq 0 ]
    [[ "$output" == *"repos not cloned locally (not inspected):"* ]]
    [ "$(grep -c '^  missing$' <<< "$output")" -eq 1 ]
    grep -Fq "[0 inspected]  0 clean   0 with problems   1 not cloned" <<< "$output"
    ! grep -Eq 'fetch|pull' "$HOME/git.calls"
    [ ! -e "$HOME/nya.calls" ]
}

@test "status ends with repos and paths that have unresolved conflicts" {
    _seed_tsv repo core test active
    local_repo="$(_seed_clone repo)"
    git -C "$local_repo" checkout -qb other
    printf 'changed on other branch\n' > "$local_repo/README.md"
    git -C "$local_repo" add README.md
    git -C "$local_repo" commit -qm 'other change'
    git -C "$local_repo" checkout -q main
    printf 'changed on main\n' > "$local_repo/README.md"
    git -C "$local_repo" add README.md
    git -C "$local_repo" commit -qm 'main change'
    run git -C "$local_repo" merge other
    [ "$status" -ne 0 ]

    run bash "$UT_BIN" status repo

    [ "$status" -eq 0 ]
    [[ "$output" == *$'repos con conflictos sin resolver:\n  repo\t1 archivo(s) con conflicto: README.md'* ]]
    [[ "$output" == *$'\n  repo\t1 archivo(s) con conflicto: README.md\n'* ]]
}
