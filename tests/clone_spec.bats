#!/usr/bin/env bats
# clone_spec.bats -- owner/repo handling in ut (specs, add, dispatch).
# Covers the pure helpers in registry.sh and sync.sh; no real remote.

load helpers

setup() {
    setup_env
    . "$LIB_UT/registry.sh"
    . "$LIB_UT/sync.sh"
}

# --- _spec_parse --------------------------------------------------------

@test "spec_parse: owner/repo -> kind=spec owner name" {
    run _spec_parse PickleHik3/termux-launcher
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'spec\tPickleHik3\ttermux-launcher')" ]
}

@test "spec_parse: plain name -> kind=name" {
    run _spec_parse clipso
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'name\t\tclipso')" ]
}

@test "spec_parse: absolute path rejected" {
    run _spec_parse /etc/passwd
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a GitHub spec"* ]]
}

@test "spec_parse: tilde path rejected" {
    run _spec_parse '~/repo'
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a GitHub spec"* ]]
}

@test "spec_parse: nested owner/a/b rejected" {
    run _spec_parse owner/a/b
    [ "$status" -ne 0 ]
    [[ "$output" == *"expected owner/repo"* ]]
}

@test "spec_parse: empty owner or name rejected" {
    run _spec_parse /repo
    [ "$status" -ne 0 ]
    run _spec_parse owner/
    [ "$status" -ne 0 ]
}

# --- _spec_url / _spec_dir ---------------------------------------------

@test "spec_url: spec builds ssh URL from owner/name" {
    run _spec_url spec PickleHik3 termux-launcher
    [ "$status" -eq 0 ]
    [ "$output" = "git@github.com:PickleHik3/termux-launcher.git" ]
}

@test "spec_url: name delegates to repo_url (registered owner)" {
    _seed_tsv myrepo core d active
    _seed_tsv withowner core d active
    # override owner in the row for withowner
    python3 - "$TSV" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).readlines()
out = []
for l in lines:
    c = l.rstrip("\n").split("\t")
    if c[0] == "withowner": c[4] = "acme"
    out.append("\t".join(c) + "\n")
open(p, "w").writelines(out)
PY
    _reload_cache
    run _spec_url name '' withowner
    [ "$status" -eq 0 ]
    [ "$output" = "git@github.com:acme/withowner.git" ]
}

@test "spec_dir: spec resolves under DST by basename" {
    run _spec_dir spec PickleHik3 termux-launcher
    [ "$status" -eq 0 ]
    [ "$output" = "$UNIX_TOOLKIT_TOOLS/termux-launcher" ]
}

@test "spec_dir: name resolves via repo_dir" {
    _seed_tsv myrepo core d active
    _reload_cache
    run _spec_dir name '' myrepo
    [ "$status" -eq 0 ]
    [ "$output" = "$UNIX_TOOLKIT_TOOLS/myrepo" ]
}

# --- _clone_specs -------------------------------------------------------

@test "clone_specs: emits clone pair with owner-derived URL" {
    run _clone_specs PickleHik3/termux-launcher
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'clone\ttermux-launcher\t%s\t%s' \
        "$UNIX_TOOLKIT_TOOLS/termux-launcher" \
        "git@github.com:PickleHik3/termux-launcher.git")" ]
}

@test "clone_specs: existing clone emits skip" {
    mkdir -p "$UNIX_TOOLKIT_TOOLS/termux-launcher/.git"
    run _clone_specs PickleHik3/termux-launcher
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'skip\ttermux-launcher\t%s' "$UNIX_TOOLKIT_TOOLS/termux-launcher")" ]
}

@test "clone_specs: multiple specs each on its own line" {
    run _clone_specs a/one b/two
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 2 ]
    [[ "${lines[0]}" == *"one"* ]]
    [[ "${lines[1]}" == *"two"* ]]
}

# --- cmd_add with owner/repo -------------------------------------------

@test "add: owner/repo writes owner into column 5" {
    _seed_empty_tsv_for_add
    run cmd_add PickleHik3/termux-launcher tool 'launcher'
    [ "$status" -eq 0 ]
    run awk -F'\t' '$1=="termux-launcher" {print $5}' "$TSV"
    [ "$output" = "PickleHik3" ]
}

@test "add: legacy form still defaults owner to GITHUB_USER" {
    _seed_empty_tsv_for_add
    run cmd_add myrepo tool 'mine'
    [ "$status" -eq 0 ]
    run awk -F'\t' '$1=="myrepo" {print $5}' "$TSV"
    [ "$output" = "test-user" ]
}

@test "add: legacy fourth positional owner honored" {
    _seed_empty_tsv_for_add
    run cmd_add myrepo tool 'mine' acme
    [ "$status" -eq 0 ]
    run awk -F'\t' '$1=="myrepo" {print $5}' "$TSV"
    [ "$output" = "acme" ]
}

_seed_empty_tsv_for_add() {
    printf 'name\ttags\tdesc\tstate\towner\tpath\n' > "$TSV"
}
