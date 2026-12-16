#!/usr/bin/env bash
# One semantic palette for ut and its installer. Children stay plain;
# our own output honors the user's original NO_COLOR and each stream's TTY.
_UT_NO_COLOR="${_UT_NO_COLOR-${NO_COLOR:-}}"
_ut_use_color() {
    [ -z "$_UT_NO_COLOR" ] && [ "${TERM:-dumb}" != dumb ] && [ -t "$1" ]
}

# Muted custom accents on 256-color terminals, readable ANSI fallback.
_UT_SUCCESS=92; _UT_WARNING=93; _UT_ERROR=91; _UT_INFO=96
_UT_HEADING=95; _UT_DESCRIPTION=37
case "${TERM:-}" in
    *256color*|*direct*)
        _UT_SUCCESS='38;5;150'; _UT_WARNING='38;5;180'
        _UT_ERROR='38;5;174'; _UT_INFO='38;5;110'
        _UT_HEADING='38;5;147'; _UT_DESCRIPTION='38;5;250'
        ;;
esac
G=''; Y=''; R=''; C=''; H=''; D=''; B=''; Z=''
if _ut_use_color 1; then
    G=$'\033['"${_UT_SUCCESS}m"; Y=$'\033['"${_UT_WARNING}m"
    R=$'\033['"${_UT_ERROR}m"; C=$'\033['"${_UT_INFO}m"
    H=$'\033['"${_UT_HEADING}m"; D=$'\033['"${_UT_DESCRIPTION}m"
    B=$'\033[1m'; Z=$'\033[0m'
fi

# repo_color <tool> -- terminal color for a repo owner tool.
# Follow the same NO_COLOR and TTY rules as the rest of ut output.
repo_color() {
    _ut_use_color 1 || return 0
    case "${1:-}" in
        miau-dio) printf '\033[93m' ;;
        pppdf)      printf '\033[91m' ;;
        ksite)    printf '\033[94m' ;;
        *)        printf '\033[92m' ;;
    esac
}

_ut_message() {
    local code="$1" label="$2" stream="$3" color='' reset=''
    shift 3
    if _ut_use_color "$stream"; then
        color=$'\033['"${code}m"; reset=$'\033[0m'
    fi
    printf '%s[%s]%s %s\n' "$color" "$label" "$reset" "$*" >&"$stream"
}
ok()   { _ut_message "1;$_UT_SUCCESS" OK 1 "$@"; }
warn() { _ut_message "1;$_UT_WARNING" WARN 2 "$@"; }
err()  { _ut_message "1;$_UT_ERROR" ERROR 2 "$@"; }
info() { _ut_message "1;$_UT_INFO" INFO 1 "$@"; }
bold() { printf '%s%s%s\n' "$B" "$*" "$Z"; }
