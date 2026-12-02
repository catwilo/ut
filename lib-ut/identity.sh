#!/bin/sh
# Nina node identity used by repository locks.

_gen_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen
    else
        date +%s%N
    fi
}

_machine_seed() {
    if [ -r /etc/machine-id ]; then
        cat /etc/machine-id
        return
    fi
    seed=${MACHINE_SEED:-${NINA_BASE:-$HOME/.local/share/nina}/state/machine-seed}
    [ -s "$seed" ] || { printf "[ERROR] Nina machine seed missing: %s\n" "$seed" >&2; return 1; }
    cat "$seed"
}

node_id() {
    _machine_seed | sha256sum | cut -c1-16
}

node_alias() {
    db=${NODES_DB:-$HOME/.nina-registry/nodes.db}
    id=$(node_id) || return 1
    [ -r "$db" ] || return 0
    awk -v id="$id" 'BEGIN { RS=""; FS="\n" } { alias=""; owner=""; for (i=1;i<=NF;i++) { if (index($i,"alias: ")==1) alias=substr($i,8); if (index($i,"node_id: ")==1) owner=substr($i,10) } if (owner==id) {print alias; exit} }' "$db"
}
