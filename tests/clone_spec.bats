#!/usr/bin/env bats
# clone_spec.bats -- owner/repo handling in ut (specs, add, dispatch).
# Covers the pure helpers in registry.sh and sync.sh; no real remote.

load helpers

setup() {
    setup_env
    . "$LIB_UT/registry.sh"
    . "$LIB_UT/sync.sh"
    . "$LIB_UT/admin.sh"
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

# --- _git_owner / _registry_autoadd / cmd_reconcile --------------------

@test "git_owner: derives owner from ssh origin" {
    d="$(_seed_clone withssh)"
    git -C "$d" remote add origin git@github.com:acme/withssh.git
    run _git_owner "$d"
    [ "$status" -eq 0 ]
    [ "$output" = "acme" ]
}

@test "git_owner: derives owner from https origin" {
    d="$(_seed_clone withhttps)"
    git -C "$d" remote add origin https://github.com/acme/withhttps.git
    run _git_owner "$d"
    [ "$status" -eq 0 ]
    [ "$output" = "acme" ]
}

@test "git_owner: non-github origin yields empty" {
    d="$(_seed_clone withother)"
    git -C "$d" remote add origin git@gitlab.com:acme/withother.git
    run _git_owner "$d"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "registry_autoadd: adds row with uncat/auto-registered convention" {
    printf 'name\ttags\tdesc\tstate\towner\tpath\n' > "$TSV"
    d="$(_seed_clone auto)"
    git -C "$d" remote add origin git@github.com:acme/auto.git
    run _registry_autoadd auto "$d"
    [ "$status" -eq 0 ]
    run awk -F'\t' '$1=="auto" {print $2"|"$3"|"$5}' "$TSV"
    [ "$output" = "uncat|auto-registered|acme" ]
}

@test "registry_autoadd: no-op when row exists" {
    printf 'name\ttags\tdesc\tstate\towner\tpath\nauto\tcore\thandmade\tactive\tme\t\n' > "$TSV"
    d="$(_seed_clone auto)"
    _registry_autoadd auto "$d"
    run awk -F'\t' '$1=="auto" {print $2}' "$TSV"
    [ "$output" = "core" ]
}

@test "reconcile: adopts clone missing from registry" {
    printf 'name\ttags\tdesc\tstate\towner\tpath\n' > "$TSV"
    d="$(_seed_clone orphan)"
    git -C "$d" remote add origin git@github.com:acme/orphan.git
    run cmd_reconcile
    [ "$status" -eq 0 ]
    run grep -c '^orphan	' "$TSV"
    [ "$output" = "1" ]
}

@test "reconcile: leaves registered clones untouched" {
    printf 'name\ttags\tdesc\tstate\towner\tpath\nalready\tcore\tkeep\tactive\tme\t\n' > "$TSV"
    d="$(_seed_clone already)"
    git -C "$d" remote add origin git@github.com:acme/already.git
    run cmd_reconcile
    [ "$status" -eq 0 ]
    run awk -F'\t' '$1=="already" {print $2"|"$3"|"$5}' "$TSV"
    [ "$output" = "core|keep|me" ]
}

@test "reconcile: idempotent (second run adopts nothing)" {
    printf 'name\ttags\tdesc\tstate\towner\tpath\n' > "$TSV"
    d="$(_seed_clone once)"
    git -C "$d" remote add origin git@github.com:acme/once.git
    cmd_reconcile >/dev/null 2>&1
    _reload_cache
    run cmd_reconcile
    [ "$status" -eq 0 ]
    run grep -c '^once	' "$TSV"
    [ "$output" = "1" ]
}


@test "untrack: publishes registry removal while retaining local clone" {
    _seed_tsv cora-data core "Private data" active
    d="$(_seed_clone cora-data)"
    publish_log="$BATS_TEST_TMPDIR/publish.log"
    _tsv_publish() { printf "%s\n" "$1" > "$publish_log"; }

    run cmd_untrack cora-data
    [ "$status" -eq 0 ]
    run grep -c "^cora-data\t" "$TSV"
    [ "$status" -ne 0 ]
    [ -d "$d/.git" ]
    [ "$(cat "$publish_log")" = "untrack cora-data" ]
}

@test "untrack: returns failure if publishing registry removal fails" {
    _seed_tsv cora-data core "Private data" active
    _seed_clone cora-data >/dev/null
    _tsv_publish() { return 1; }

    run cmd_untrack cora-data
    [ "$status" -ne 0 ]
    run grep -c "^cora-data\t" "$TSV"
    [ "$status" -ne 0 ]
}


@test "tsv_publish: reports a failed remote push" {
    git -C "$UT_HOME" init -q -b main
    git -C "$UT_HOME" config user.name test
    git -C "$UT_HOME" config user.email test@example.invalid
    printf "name\ttags\tdesc\tstate\towner\tpath\n" > "$TSV"
    git -C "$UT_HOME" add repos.tsv
    git -C "$UT_HOME" commit -q -m initial
    printf "new\tcore\tdesc\tactive\tme\t\n" >> "$TSV"
    git -C "$UT_HOME" remote add origin "$UT_HOME/missing-remote.git"

    run _tsv_publish "untrack new"
    [ "$status" -ne 0 ]
    [[ "$output" == *"repos.tsv could not be rebased"* ]]
}


@test "tsv_publish: merges distinct concurrent repo registrations and retries push" {
    local remote="$BATS_TEST_TMPDIR/registry.git"
    local other="$BATS_TEST_TMPDIR/other"
    git init -q --bare "$remote"
    git --git-dir="$remote" symbolic-ref HEAD refs/heads/main
    git init -q -b main "$UT_HOME"
    git -C "$UT_HOME" config user.name test
    git -C "$UT_HOME" config user.email test@example.invalid
    printf "name\ttags\tdesc\tstate\towner\tpath\nbase\tcore\tbase\tactive\tme\t\n" > "$TSV"
    git -C "$UT_HOME" add repos.tsv
    git -C "$UT_HOME" commit -q -m initial
    git -C "$UT_HOME" remote add origin "$remote"
    git -C "$UT_HOME" push -q -u origin main

    git clone -q "$remote" "$other"
    git -C "$other" config user.name other
    git -C "$other" config user.email other@example.invalid
    printf "remote-only\ttool\tremote\tactive\tme\t\n" >> "$other/repos.tsv"
    git -C "$other" add repos.tsv
    git -C "$other" commit -q -m remote-add
    git -C "$other" push -q origin main

    printf "local-only\ttool\tlocal\tactive\tme\t\n" >> "$TSV"
    run _tsv_publish "register local-only"
    [ "$status" -eq 0 ]
    grep -q '^remote-only	' "$TSV"
    grep -q '^local-only	' "$TSV"
    git -C "$UT_HOME" fetch -q origin main
    [ "$(git -C "$UT_HOME" rev-parse HEAD)" = "$(git -C "$UT_HOME" rev-parse FETCH_HEAD)" ]
}
