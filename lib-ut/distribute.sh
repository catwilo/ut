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
#     -> fija el inventario y verifica todos los checkouts
#     -> instala local y remoto solo despues de verificar la entrega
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
    printf '_ut_lock="$(git ls-remote --refs origin "refs/tags/ut-work-lock*")"\n'
    if [ -n "$_drc_lock_oid" ]; then
        printf '[ "$_ut_lock" = "$(printf "%%s\\trefs/tags/ut-work-lock" "%s")" ] || { echo "repo lock changed; refusing distribution" >&2; exit 1; }\n' "$_drc_lock_oid"
    else
        printf '[ -z "$_ut_lock" ] || { echo "repo locked; refusing distribution" >&2; exit 1; }\n'
    fi
    printf '_ut_branch="$(git symbolic-ref --quiet --short HEAD)" || _ut_branch=""\n'
    printf '[ "$(git for-each-ref --format="%%(refname:short)" refs/heads)" = main ] || { echo "close local branches before distribution" >&2; exit 1; }\n'
    printf '[ "$_ut_branch" = main ] || { echo "distribution requires checked-out main" >&2; exit 1; }\n'
    printf '_ut_core="$(ut path sync-core)/lib-sync-core/sync.sh"\n'
    printf '[ -r "$_ut_core" ] || { echo "sync-core is required but missing at $_ut_core; rerun nodorin bootstrap or install sync-core with ut, then retry" >&2; exit 1; }\n'
    printf '_ut_h="$(bash -c '\'' . "$1" || exit 1; if declare -F sc_settle_pinned >/dev/null; then sc_settle_pinned "$2" main "$3"; else sc_settle "$2" main "" all "$3"; fi'\'' _ "$_ut_core" "$rpath" "%s")" || { echo "origin/main changed or checkout could not settle; retry" >&2; exit 1; }\n' "$_drc_commit"
    printf '[ "$_ut_h" = "%s" ] || { echo "origin/main changed during distribution; retry" >&2; exit 1; }\n' "$_drc_commit"
    # Record this node's post-pull HEAD in its own .ut-nodes/<alias>.tsv.
    # Resolve the node alias through Nina identity, without a fleet scan.
    # Delivery records the commit; installation leaves that record intact.
    # Keep printf flat by computing HEAD and timestamp in the worker.
    if [ "$_drc_install" = "0" ]; then
        printf 'if [ -d "$HOME/.tasks" ]; then\n'
        printf '  _ut_a="$(nina status --with-id 2>/dev/null | awk '"'"'NR == 1 && NF >= 4 {print $1}'"'"')"\n'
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
    fi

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
        printf '[ "$(git rev-parse HEAD)" = "%s" ] && [ -z "$(git status --porcelain)" ] || { echo "checkout changed during install" >&2; exit 1; }\n' "$_drc_commit"
    fi
}

# ---------------------------------------------------------------------------
# _distribute_one <repo> <install:0|1> <mode>
#   Verifica un commit en todos los nodos antes de instalar.
#   Mantiene el inventario fijo y comprueba origin despues de cada fase.
# ---------------------------------------------------------------------------
_distribute_one() {
    _do_repo="$1" _do_install="$2" _do_mode="$3"
    local _published _local_main _checkout _dirty _remote_aliases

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

    local _core="${SYNC_CORE_DIR:-$(repo_dir sync-core)}/lib-sync-core/sync.sh"
    [ -r "$_core" ] || { err "sync-core is required: $_core"; return 1; }
    _published="$(source "$_core" && sc_main_revision "$_target")" || return 1
    _local_main="$(git -C "$_target" rev-parse --verify refs/heads/main)" || return 1
    _checkout="$(git -C "$_target" symbolic-ref --quiet --short HEAD)" || _checkout=""
    _dirty="$(git -C "$_target" status --porcelain)" || return 1
    if [ "$_checkout" != main ] || [ -n "$_dirty" ]; then
        err "$_do_repo: distribution requires a clean main checkout"
        return 1
    fi
    if [ "$_local_main" != "$_published" ]; then
        [ "$(source "$_core" && sc_settle_pinned "$_target" main "$_published")" = "$_published" ] || {
            err "$_do_repo: local main could not settle on origin/main; ship unpublished commits first"
            return 1
        }
    fi


    # Freeze the transport inventory before any delivery or installation.
    local _inventory _snapshot _phase _latest _lock _local_alias
    _inventory="${_UT_NINA_STATUS:-$(NINA_STATUS_TRANSPORT=1 nina status --with-id)}" || return 1
    _local_alias="$(printf '%s\n' "$_inventory" | awk 'NR == 1 && NF >= 4 && $1 != "-" {print $1}')"
    [ -n "$_local_alias" ] || { err "cannot identify the local alias"; return 1; }
    _snapshot="$(printf '%s\n' "$_inventory" | awk 'NR > 1 && NF >= 4 && $1 !~ /^\[/ {print}')"
    _remote_aliases="$(printf '%s\n' "$_snapshot" | awk 'NF >= 4 { print $1 }')"
    if printf '%s\n' "$_remote_aliases" | grep -Fxq "$_local_alias"; then
        err "nina included the local alias in remote targets"
        return 1
    fi

    local _expected_lock=""
    if [ -n "${UT_DISTRIBUTE_LOCK_OID:-}" ]; then
        _expected_lock="$(printf '%s\trefs/tags/ut-work-lock' "$UT_DISTRIBUTE_LOCK_OID")"
    fi
    for _phase in 0 1; do
        if [ "$_phase" = 1 ]; then
            [ "$_do_install" = 1 ] || break
            if [ -f "$_target/install.sh" ]; then
                info "running install.sh on local..."
                bash "$_target/install.sh" || { err "$_do_repo local install failed"; return 1; }
                ok "local install complete"
            else
                warn "no install.sh for $_do_repo, skipping local install"
            fi
        fi
        if [ -n "$_remote_aliases" ]; then
            _remote_cmd="$(_distribute_remote_cmd "$_do_repo" "$_phase" "$_published" "${UT_DISTRIBUTE_LOCK_OID:-}")" || return 1
            local -a _mode_args=()
            [ "$_do_mode" = auto ] || _mode_args=(--mode "$_do_mode")
            UT_DISTRIBUTE_TARGETS="$_snapshot" NYA_SOURCE_CMD='printenv UT_DISTRIBUTE_TARGETS' \
                NYA_BUILTIN_GROUPS=1 nya run "${_mode_args[@]}" @all -- "$_remote_cmd" || {
                err "$_do_repo distribution phase $_phase failed"
                return 1
            }
        fi
        _latest="$(source "$_core" && sc_main_revision "$_target")" || return 1
        _lock="$(git -C "$_target" ls-remote --refs origin "refs/tags/ut-work-lock*")" || return 1
        if [ "$_lock" != "$_expected_lock" ] ||
            [ "$_latest" != "$_published" ] ||
            [ "$(git -C "$_target" rev-parse HEAD)" != "$_published" ] ||
            [ -n "$(git -C "$_target" status --porcelain)" ]; then
            err "$_do_repo changed during distribution; retry"
            return 1
        fi
    done

    log_change "$_do_repo" "distribute"
    if [ "$_do_install" = 1 ]; then
        log_change "$_do_repo" "install"
    fi
    return 0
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
