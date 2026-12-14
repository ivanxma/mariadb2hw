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
if pid=$(instance_pid); then
    printf '%s is already running or starting (PID %s).\n' "$NAME" "$pid"
    exit 0
fi
load_instance
admin=$(runtime_executable "$BASEDIR" bin/mariadb-admin bin/mysqladmin) || die "Admin client missing from $BASEDIR/bin."
client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) || die "SQL client missing from $BASEDIR/bin."
[[ $(server_option "$CNF" socket) == "$SOCKET" &&
   $(server_option "$CNF" 'pid[-_]file') == "$PID_FILE" ]] ||
    die "Keep the instance socket and PID file paths set by the configuration script."
check_instance_conflicts

[[ -f $DATADIR/mysql/global_priv.frm ]] ||
    die "Data directory is not initialized: $DATADIR. Run ./03-init-mariadb.sh $NAME first."
require_local_dir "$LOG_DIR"

# Let MariaDB handle stale sockets when binding. Leave other files in place.
[[ ! -L $SOCKET && ( ! -e $SOCKET || -S $SOCKET ) ]] || die "Unexpected file at $SOCKET."

launcher_log="$LOG_DIR/$NAME.startup.log"
nohup "$SERVER" "--defaults-file=$CNF" \
    </dev/null >>"$launcher_log" 2>&1 9>&- &
pid=$!
printf '%s\n' "$pid" > "$LAUNCH_PID"

deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f -- "$LAUNCH_PID"
        die "MariaDB exited during startup. See $ERROR_LOG and $launcher_log."
    fi
    if [[ -S $SOCKET && -r $PID_FILE && $(<"$PID_FILE") == "$pid" ]] &&
        timeout 2 "$admin" --no-defaults --protocol=socket --socket="$SOCKET" \
            --connect-timeout=1 ping >/dev/null 2>&1; then
        printf 'Started %s on TCP port %s (PID %s).\n' "$NAME" "$PORT" "$pid"
        printf 'Connect with: %q --defaults-file=%q --protocol=socket --user=%q\n' \
            "$client" "$CNF" "$(id -un)"
        exit 0
    fi
    sleep 1
done
die "MariaDB did not report ready within 60 seconds. PID $pid may still be starting. See $ERROR_LOG and $launcher_log."
