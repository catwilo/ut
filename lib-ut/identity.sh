#!/bin/sh
# Node identity comes from Ninas public interface.

_gen_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen
    else
        date +%s%N
    fi
}

node_id() {
    identity=$(nina identity show) || return 1
    printf "%s\n" "${identity%% *}"
}

node_alias() {
    identity=$(nina identity show) || return 1
    printf "%s\n" "${identity#* }"
}
