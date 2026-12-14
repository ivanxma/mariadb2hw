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
if pid=$(instance_pid); then
    printf '%s is already running or starting (PID %s).\n' "$NAME" "$pid"
    exit 0
fi
load_instance
check_instance_conflicts
[[ -f $DATADIR/mysql.ibd ]] || die "Data directory is not initialized: $DATADIR. Run ./03-init-mysql.sh $NAME first."
require_local_dir "$LOG_DIR"
[[ ! -L $SOCKET && ( ! -e $SOCKET || -S $SOCKET ) ]] || die "Unexpected file at $SOCKET."

launcher_log="$LOG_DIR/$NAME.startup.log"
nohup "$BASEDIR/bin/mysqld" "--defaults-file=$CNF" \
    </dev/null >>"$launcher_log" 2>&1 9>&- &
pid=$!
printf '%s\n' "$pid" > "$LAUNCH_PID"

deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f -- "$LAUNCH_PID"
        die "MySQL exited during startup. See $ERROR_LOG and $launcher_log."
    fi
    if [[ -S $SOCKET && -r $PID_FILE && $(<"$PID_FILE") == "$pid" ]] &&
        timeout 2 "${client_env[@]}" "$BASEDIR/bin/mysqladmin" --no-defaults \
            --protocol=socket "--socket=$SOCKET" --user=root --connect-timeout=1 ping >/dev/null 2>&1; then
        printf 'Started %s on TCP port %s (PID %s).\n' "$NAME" "$PORT" "$pid"
        printf 'Connect with: MYSQL_HISTFILE=/dev/null %q ' "${client_env[0]}"
        printf '%q ' "${client_env[@]:1}" "${client[@]:${#client_env[@]}}" --connect-expired-password
        printf '\n'
        exit 0
    fi
    sleep 1
done
die "MySQL did not report ready within 60 seconds. PID $pid may still be starting. See $ERROR_LOG and $launcher_log."
