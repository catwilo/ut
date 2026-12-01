#!/usr/bin/env bash
# One semantic palette for ut and its installer. Children stay plain;
# our own output honors the user's original NO_COLOR and each stream's TTY.
_UT_NO_COLOR="${_UT_NO_COLOR-${NO_COLOR:-}}"
_ut_use_color() {
    [ -z "$_UT_NO_COLOR" ] && [ "${TERM:-dumb}" != dumb ] && [ -t "$1" ]
}

G=''; Y=''; R=''; C=''; B=''; Z=''
if _ut_use_color 1; then
    G=$'\033[92m'; Y=$'\033[93m'; R=$'\033[91m'
    C=$'\033[96m'; B=$'\033[1m'; Z=$'\033[0m'
fi

_ut_message() {
    local code="$1" label="$2" stream="$3" color='' reset=''
    shift 3
    if _ut_use_color "$stream"; then
        color=$'\033['"${code}m"; reset=$'\033[0m'
    fi
    printf '%s[%s]%s %s\n' "$color" "$label" "$reset" "$*" >&"$stream"
}
ok()   { _ut_message '1;92' OK 1 "$@"; }
warn() { _ut_message '1;93' WARN 2 "$@"; }
err()  { _ut_message '1;91' ERROR 2 "$@"; }
info() { _ut_message '1;96' INFO 1 "$@"; }
bold() { printf '%s%s%s\n' "$B" "$*" "$Z"; }
