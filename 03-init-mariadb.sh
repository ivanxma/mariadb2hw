#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s [INSTANCE | etc/INSTANCE.cnf]\n' "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [INSTANCE | etc/INSTANCE.cnf]"
require_linux

select_instance "${1:-}"
lock_instances
load_instance
check_instance_conflicts
printf 'Configuration: %s\nMariaDB basedir: %s\nData directory: %s\n' "$CNF" "$BASEDIR" "$DATADIR"
initialize_datadir
printf 'Database files are ready for %s.\n' "$NAME"
