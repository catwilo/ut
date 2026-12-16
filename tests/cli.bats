#!/usr/bin/env bats
# cli.bats -- comportamiento observable del entrypoint ut.
#
# Nota: el entrypoint valida repos.tsv al arrancar aunque el comando no
# lo necesite (help, version). Bug registrado como tarea aparte. Los
# tests siembran un TSV vacio para no bloquearse en esa validacion.

load helpers

setup() { setup_env; }

# _ut <args> -- invocar el binario real con el entorno aislado.
_ut() { bash "$UT_BIN" "$@"; }

# _seed_empty_tsv -- repos.tsv con solo el header.
_seed_empty_tsv() {
    printf 'name\ttags\tdesc\tstate\towner\tpath\n' > "$TSV"
}

@test "ut help: exit 0 con las secciones LEER, SCOPE y GIT" {
    _seed_empty_tsv
    run _ut help
    [ "$status" -eq 0 ]
    [[ "$output" == *"LEER"* ]]
    [[ "$output" == *"SCOPE"* ]]
    [[ "$output" == *"GIT"* ]]
}

@test "ut help: seccion SCOPE describe --all y repos tocados" {
    _seed_empty_tsv
    run _ut help
    [ "$status" -eq 0 ]
    [[ "$output" == *"TOCADOS"* ]]
    [[ "$output" == *"--all"* ]]
}

@test "ut con UT_HOME sin repos.tsv: falla, no cae al registro del HOME" {
    # Registro falso en el HOME que NO debe ser usado: UT_HOME es la
    # fuente unica cuando esta seteado. El fallback silencioso al
    # checkout del usuario violaria el aislamiento y usaria el
    # registro real sin que el llamador lo sepa.
    mkdir -p "$HOME/unix-toolkit-tools/ut"
    printf 'name\ttags\tdesc\tstate\towner\tpath\nrealish\ttag\td\tactive\tu\t\n' > "$HOME/unix-toolkit-tools/ut/repos.tsv"
    rm -f "$TSV"
    run _ut list
    [ "$status" -ne 0 ]
    [[ "$output" == *"repos.tsv not found"* ]]
    [[ "$output" != *"realish"* ]]
}

@test "ut sin repos.tsv: exit != 0 con mensaje" {
    rm -f "$TSV"
    run _ut list
    [ "$status" -ne 0 ]
    [[ "$output" == *"repos.tsv not found"* ]]
}

@test "ut path <repo>: imprime ruta absoluta bajo DST" {
    _seed_tsv myrepo "core" "d" active
    run _ut path myrepo
    [ "$status" -eq 0 ]
    [ "$output" = "$UNIX_TOOLKIT_TOOLS/myrepo" ]
}

@test "ut path sin argumento: exit != 0 con usage" {
    _seed_empty_tsv
    run _ut path
    [ "$status" -ne 0 ]
    [[ "$output" == *"usage"* ]]
}

@test "ut comando desconocido: exit != 0 con usage" {
    _seed_empty_tsv
    run _ut noexiste
    [ "$status" -ne 0 ]
}

@test "ut list local: lista clones reales, no el registro entero" {
    _seed_tsv a "core" "d" active
    _seed_tsv b "core" "d" active
    _seed_clone a >/dev/null
    run _ut list local
    [ "$status" -eq 0 ]
    # El comando imprime el path del find, que contiene el TMPDIR de bats.
    # Verificar por linea exacta: solo '  a' aparece, '  b' no.
    [[ "$output" == *"  a"* ]]
    ! grep -qx '  b' <<< "$output"
}

@test "ut list imprime repos y no falla al colorear herramientas" {
    printf "name\ttags\tdesc\tstate\towner\tpath\ttool\nrepo-a\tcore\tdesc\tactive\tu\t\tpppdf\nrepo-b\tweb\tdesc\tactive\tu\t\tksite\n" > "$TSV"
    run _ut list
    [ "$status" -eq 0 ]
    [[ "$output" == *"repo-a"* ]]
    [[ "$output" == *"repo-b"* ]]
}

@test "ut machines usa nina status para enumerar nodos" {
    _seed_empty_tsv
    cat > "$BIN/nya" <<'FAKE_NYA'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/nya.log"
printf 'remote status output\n'
FAKE_NYA
    chmod +x "$BIN/nya"
    run _ut machines
    [ "$status" -eq 0 ]
    [[ "$output" == *"db2 [debian]"* ]]
    [[ "$output" == *"remote status output"* ]]
    [ "$(cat "$HOME/nya.log")" = "db2 ut status" ]
}

@test "ut machines diff no depende de devices.db" {
    _seed_empty_tsv
    cat > "$BIN/nya" <<'FAKE_NYA'
#!/usr/bin/env bash
cat >/dev/null
exit 0
FAKE_NYA
    chmod +x "$BIN/nya"
    run _ut machines diff
    [ "$status" -eq 0 ]
    [[ "$output" == *"all 0 repos in sync across: local db2"* ]]
}
