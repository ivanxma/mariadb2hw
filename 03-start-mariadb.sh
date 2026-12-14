#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s [INSTANCE]\n' "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [INSTANCE]"
require_linux
select_instance "${1:-}"
lock_instances
if pid=$(instance_pid); then
    printf '%s is already running or starting (PID %s).\n' "$NAME" "$pid"
    exit 0
fi
load_instance
[[ $(server_option "$CNF" socket) == "$SOCKET" &&
   $(server_option "$CNF" 'pid[-_]file') == "$PID_FILE" ]] ||
    die "Keep the instance socket and PID file paths set by the configuration script."
check_instance_conflicts

require_local_dir "$DATA_DIR"
require_local_dir "$LOG_DIR"
if [[ ! -f $DATADIR/mysql/global_priv.frm ]]; then
    [[ ! -e $DATADIR || -d $DATADIR ]] || die "Expected a data directory: $DATADIR"
    if [[ -d $DATADIR && -n $(find "$DATADIR" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        die "Data directory is nonempty and has no MariaDB system tables: $DATADIR"
    fi
    staging=$(mktemp -d "$DATA_DIR/.bootstrap.XXXXXXXX")
    trap 'rm -rf -- "$staging"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf 'Initializing %s\n' "$DATADIR"
    "$BASEDIR/scripts/mariadb-install-db" --no-defaults --basedir="$BASEDIR" \
        --datadir="$staging" --auth-root-authentication-method=socket \
        --auth-root-socket-user="$(id -un)" --skip-test-db --skip-name-resolve ||
        die "Initialization failed for $NAME."
    [[ -f $staging/mysql/global_priv.frm ]] || die "MariaDB system tables were not created."
    mv -T -- "$staging" "$DATADIR"
    trap - EXIT INT TERM
fi

# Let MariaDB handle stale sockets when binding. Leave other files in place.
[[ ! -L $SOCKET && ( ! -e $SOCKET || -S $SOCKET ) ]] || die "Unexpected file at $SOCKET."

launcher_log="$LOG_DIR/$NAME.startup.log"
nohup "$BASEDIR/bin/mariadbd" "--defaults-file=$CNF" \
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
        timeout 2 "$BASEDIR/bin/mariadb-admin" --no-defaults --protocol=socket --socket="$SOCKET" \
            --connect-timeout=1 ping >/dev/null 2>&1; then
        printf 'Started %s on TCP port %s (PID %s).\n' "$NAME" "$PORT" "$pid"
        printf 'Connect with: %q --defaults-file=%q --protocol=socket --user=%q\n' \
            "$BASEDIR/bin/mariadb" "$CNF" "$(id -un)"
        exit 0
    fi
    sleep 1
done
die "MariaDB did not report ready within 60 seconds. PID $pid may still be starting. See $ERROR_LOG and $launcher_log."
