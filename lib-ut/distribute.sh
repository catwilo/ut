#!/usr/bin/env bash
# lib-ut/distribute.sh -- distribucion a nodos via nya.
#
# RESPONSABILIDAD UNICA: armar el comando remoto por repo (resolucion
# de path, fast-forward, install opcional) y delegarlo al orquestador de nodos
# (nya run). Ut retiene su politica; nya retiene el transporte.
#
# Modelo:
#   ut distribute <repo> [--install] [--mix|--quiet|--panes]
#     -> arma el comando remoto por repo
#     -> corre install.sh local si --install
#     -> invoca: nya run [--mode M] @all -- "<comando>"
#
# Lo que queda en ut (politica):
#   - que es "install": bash install.sh en el root del repo.
#
# Lo que va a nya (transporte):
#   - fan-out paralelo, modos, warm-up de multiplex, protocolo
#     .log/.rc, Ctrl-C en dos fases, retencion.
#
# sourced by ./ut; expects $TSV, $DST set by the entrypoint.
# depends on lib-ut/changelog.sh (log_change), lib-ut/query.sh (repo_dir,
# repos_for_target).

# ---------------------------------------------------------------------------
# _distribute_remote_cmd <repo> <do_install> <expected_commit> [lock_oid]
#   Arma el comando remoto que hace todo el trabajo por nodo:
#     1. resolver path con `ut path <repo>`; si no existe, clonar el repo.
#     2. verificar el lock y actualizar main con sync-core.
#     3. si do_install=1 y hay install.sh, correrlo. Si el repo declara
#        .ut-install-root, correr con sudo. Sin TTY, sudo falla rapido
#        (mensaje claro) en vez de colgarse.
#   El comando va al worker de nya tal cual (nya no lo interpreta).
# ---------------------------------------------------------------------------
_distribute_remote_cmd() {
    local _drc_repo="$1" _drc_install="$2" _drc_commit="$3" _drc_lock_oid="${4:-}"

    printf 'set -e\n'
    printf 'export PATH="$HOME/.local/bin:$PATH"\n'
    printf 'rpath="$(ut path %s 2>/dev/null || true)"\n' "$_drc_repo"
    printf 'if [ -z "$rpath" ] || [ ! -d "$rpath/.git" ]; then\n'
    printf '    ut clone %s/%s\n' "$GITHUB_USER" "$_drc_repo"
    printf '    rpath="$(ut path %s)"\n' "$_drc_repo"
    printf 'fi\n'
    printf 'cd "$rpath"\n'
    printf '_ut_lock="$(git ls-remote --refs origin refs/tags/ut-work-lock)"\n'
    if [ -n "$_drc_lock_oid" ]; then
        printf '_ut_lock_oid="$(printf "%%s" "$_ut_lock" | cut -f1)"\n'
        printf '[ "$_ut_lock_oid" = "%s" ] || { echo "repo lock changed; refusing distribution" >&2; exit 1; }\n' "$_drc_lock_oid"
    else
        printf '[ -z "$_ut_lock" ] || { echo "repo locked; refusing distribution" >&2; exit 1; }\n'
    fi
    printf '_ut_branch="$(git symbolic-ref --quiet --short HEAD)" || _ut_branch=""\n'
    printf '[ "$_ut_branch" = main ] || { echo "distribution requires checked-out main" >&2; exit 1; }\n'
    printf '_ut_core="$(ut path sync-core)/lib-sync-core/sync.sh"\n'
    printf '[ -r "$_ut_core" ] || { echo "sync-core is required but missing at $_ut_core; rerun nodorin bootstrap or install sync-core with ut, then retry" >&2; exit 1; }\n'
    printf '_ut_h="$(bash -c '\'' . "$1" && sc_settle "$2" main'\'' _ "$_ut_core" "$rpath")"\n'
    printf '[ "$_ut_h" = "%s" ] || { echo "origin/main changed during distribution; retry" >&2; exit 1; }\n' "$_drc_commit"
    # Record this node's post-pull HEAD in its own .ut-nodes/<alias>.tsv.
    # Inline (no new ut subcommand): resolves alias from the node's own
    # nina status and appends. Never fails the worker. The nested printf
    # is kept flat by pre-computing HEAD and timestamp into shell vars.
    printf 'if [ -d "$HOME/.tasks" ]; then\n'
    printf '  _ut_a="$(nina status 2>/dev/null | sed -n 1p | cut -d" " -f1)"\n'
    printf '  # No hostname fallback: a made-up alias (a, localhost) creates an\n'
    printf '  # orphan manifest no reader can match. Skip instead.\n'
    printf '  if [ -n "$_ut_a" ] && [ "$_ut_a" != "-" ]; then\n'
    printf '    mkdir -p "$HOME/.tasks/.ut-nodes"\n'
    printf '    _ut_t="$(date +%%s)"\n'
    printf '    _ut_f="$HOME/.tasks/.ut-nodes/$_ut_a.tsv"\n'
    printf '    [ -f "$_ut_f" ] && { awk -v r="%s" '"'"'$1 != r'"'"' "$_ut_f" > "$_ut_f.tmp" && mv -f "$_ut_f.tmp" "$_ut_f"; }\n' "$_drc_repo"
    printf '    printf "%%s\\t%%s\\t%%s\\n" "%s" "$_ut_h" "$_ut_t" >> "$_ut_f" 2>/dev/null || true\n' "$_drc_repo"
    printf '  fi\n'
    printf 'fi\n'

    if [ "$_drc_install" = "1" ]; then
        printf 'if [ -f install.sh ]; then\n'
        printf '    if [ -f .ut-install-root ]; then\n'
        printf '        if sudo -n true 2>/dev/null; then\n'
        printf '            sudo bash install.sh\n'
        printf '        else\n'
        printf '            echo "install.sh requires root; sudo needs password and no TTY available" >&2\n'
        printf '            exit 1\n'
        printf '        fi\n'
        printf '    else\n'
        printf '        bash install.sh\n'
        printf '    fi\n'
        printf 'fi\n'
    fi
}

# ---------------------------------------------------------------------------
# _distribute_one <repo> <install:0|1> <mode>
#   Corre install.sh local si --install y delega el trabajo remoto a nya.
#   Ut confia en el rc agregado de nya: 0 si todos OK, 1 si alguno fallo.
# ---------------------------------------------------------------------------
_distribute_one() {
    _do_repo="$1" _do_install="$2" _do_mode="$3"
    local _published _local_main _checkout _dirty _local_alias _remote_aliases

    case "$_do_install" in 0|1) ;; *) die "_distribute_one: _do_install must be 0 or 1, got: $_do_install" ;; esac
    case "$_do_mode" in auto|mix|panes|quiet) ;; *) die "_distribute_one: _do_mode must be auto, mix, panes or quiet, got: $_do_mode" ;; esac

    _target="$(repo_dir "$_do_repo")"
    [ -e "$_target/.git" ] || die "$_do_repo not cloned at $_target"

    _open_branches=""
    while IFS= read -r _branch; do
        [ -z "$_branch" ] && continue
        [ "$_branch" = "main" ] && continue
        _open_branches="${_open_branches}${_open_branches:+, }$_branch"
    done < <(git -C "$_target" for-each-ref --format='%(refname:short)' refs/heads)
    if [ -n "$_open_branches" ]; then
        die "$_do_repo has open branches: $_open_branches
Ship them with 'ut ship $_do_repo' before distributing."
    fi

    _published="$(git -C "$_target" ls-remote --exit-code --refs origin refs/heads/main)" || {
        err "$_do_repo: could not read published origin/main"
        return 1
    }
    _published="${_published%%$'\t'*}"
    _local_main="$(git -C "$_target" rev-parse --verify refs/heads/main)" || return 1
    if [ "$_local_main" != "$_published" ]; then
        err "$_do_repo: local main differs from origin/main; sync or ship before distributing"
        return 1
    fi

    if [ "$_do_install" = "1" ]; then
        _checkout="$(git -C "$_target" symbolic-ref --quiet --short HEAD)" || _checkout=""
        _dirty="$(git -C "$_target" status --porcelain)" || return 1
        if [ "$_checkout" != main ] || [ -n "$_dirty" ]; then
            err "$_do_repo: local installation requires a clean main checkout"
            return 1
        fi
        if [ -f "$_target/install.sh" ]; then
            info "cmd: bash \"$_target/install.sh\""
            info "running install.sh on local..."
            if ! bash "$_target/install.sh"; then
                err "$_do_repo  local install.sh failed"
                return 1
            fi
            ok "local install complete"
        else
            warn "no install.sh for $_do_repo, skipping local install"
        fi
    fi

    _remote_cmd="$(_distribute_remote_cmd "$_do_repo" "$_do_install" "$_published" "${UT_DISTRIBUTE_LOCK_OID:-}")"

    # Nina identifies the local node as the first valid status row. Nya's
    # default @all source is remote-only; verify that source before delivery.
    _local_alias="$(nina status 2>/dev/null | awk 'NF >= 4 && $1 !~ /^\[/ { print $1; exit }')" || return 1
    [ -n "$_local_alias" ] || { err "no se pudo identificar el alias local con nina status"; return 1; }
    _remote_aliases="$(nina status --remote-only 2>/dev/null | awk 'NF >= 4 && $1 !~ /^\[/ { print $1 }')" || return 1
    if printf '%s\n' "$_remote_aliases" | grep -Fxq "$_local_alias"; then
        err "nina incluyó el nodo local ($_local_alias) entre los destinos; se canceló la distribución"
        return 1
    fi
    if [ -z "$_remote_aliases" ]; then
        info "$_do_repo · sin nodos remotos (local: $_local_alias)"
        return 0
    fi
    info "$_do_repo · local: $_local_alias; destinos: $(printf '%s\n' "$_remote_aliases" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 }')"

    # Delegar a nya. Si _do_mode=auto, no pasamos --mode: nya aplica su
    # auto-deteccion (CLIPSO_ACTIVE + TMUX + TTY). Si el invocador fijo
    # un modo explicito (--mix/--panes/--quiet), lo pasamos tal cual.
    if [ "$_do_mode" = "auto" ]; then
        info "distribute · $_do_repo"
        if nya run @all -- "$_remote_cmd"; then
            log_change "$_do_repo" "distribute"
            if [ "$_do_install" = "1" ]; then
                log_change "$_do_repo" "install"
            fi
            return 0
        fi
    else
        info "distribute · $_do_repo (modo: $_do_mode)"
        if nya run --mode "$_do_mode" @all -- "$_remote_cmd"; then
            log_change "$_do_repo" "distribute"
            if [ "$_do_install" = "1" ]; then
                log_change "$_do_repo" "install"
            fi
            return 0
        fi
    fi

    err "$_do_repo  distribute failed (nya reported non-zero)"
    return 1
}

# ---------------------------------------------------------------------------
# cmd_distribute [--install] [--mix|--quiet|--panes] <repo>
#
# Un solo repo por invocacion. No hay "distribute all": si el usuario
# tiene varios repos, los nombra explicitos o arma un loop en su shell.
# Un fan-out implicito a N repos multiplica el blast radius sin aviso y
# no se puede revisar sin inundar el terminal (con 100 repos, 100
# install.sh por nodo). La politica es: una decision, un comando.
# ---------------------------------------------------------------------------
cmd_distribute() {
    _install=0
    _mode=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --install|-i) _install=1; shift ;;
            --mix)        _mode="mix";   shift ;;
            --quiet)      _mode="quiet"; shift ;;
            --panes)      _mode="panes"; shift ;;
            *)            break ;;
        esac
    done
    _repo="${1:-}"
    [ -z "$_repo" ] && die "usage: ut distribute [--install] [--mix|--quiet|--panes] <repo>"

    if [ "$_repo" = "all" ]; then
        die "ut distribute all fue eliminado. Nombra cada repo explicito:
  ut distribute <repo1> && ut distribute <repo2>
El fan-out implicito multiplica el blast radius sin aviso."
    fi

    _distribute_one "$_repo" "$_install" "${_mode:-auto}" || return 1
    ok "distribute complete"
    return 0
}
