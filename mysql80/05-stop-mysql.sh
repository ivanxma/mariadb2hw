#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mysql-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s [INSTANCE | etc/INSTANCE.cnf]\n' "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [INSTANCE | etc/INSTANCE.cnf]"
require_linux
select_instance "${1:-}"
lock_instances
if ! pid=$(instance_pid); then
    printf 'No running MySQL process tracked for %s.\n' "$NAME"
    exit 0
fi

# MySQL handles SIGTERM as a graceful shutdown.
if ! kill -TERM "$pid"; then
    [[ $(instance_pid) != "$pid" ]] || die "Could not signal $NAME (PID $pid)."
fi
deadline=$((SECONDS + 60))
while [[ $(instance_pid) == "$pid" ]]; do
    (( SECONDS < deadline )) || die "MySQL is still shutting down (PID $pid)."
    sleep 1
done
rm -f -- "$LAUNCH_PID"
printf 'Stopped %s.\n' "$NAME"
