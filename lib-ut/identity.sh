#!/bin/sh
# Local identity comes from the first row of Nina status --with-id.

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
    local status
    status="$(nina status --with-id)" || return 1
    printf '%s\n' "$status" | awk 'NR == 1 {for (i = 1; i <= NF; i++) if ($i ~ /^node_id=/) {sub(/^node_id=/, "", $i); print $i; exit}}'
}

node_alias() {
    local status
    status="$(nina status --with-id)" || return 1
    printf '%s\n' "$status" | awk 'NR == 1 && NF >= 4 {print $1}'
}
