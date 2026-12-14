#!/usr/bin/env bash
# Sourced by the numbered scripts.
set -euo pipefail
shopt -s nullglob
umask 077

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
INSTALL_DIR="$ROOT/repo"
ETC_DIR="$ROOT/etc"
DATA_DIR="$ROOT/data"
LOG_DIR="$ROOT/logs"
RUN_DIR="$ROOT/run"

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

require_linux() {
    [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] ||
        die "These MariaDB binaries require x86_64 Linux (target: Oracle Linux 9)."
    (( EUID != 0 )) || die "Run the numbered scripts as your regular Linux account."
}

valid_name() {
    [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}$ ]]
}

valid_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

valid_ipv4() {
    local a b c d octet
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for octet in "$a" "$b" "$c" "$d"; do
        (( octet <= 255 )) || return 1
    done
}

require_local_dir() {
    [[ ! -L $1 ]] || die "Expected a directory inside the workspace: $1"
    mkdir -p -- "$1"
}

runtime_executable() {
    local basedir=$1 executable
    shift
    for executable in "$@"; do
        if [[ -f $basedir/$executable && -x $basedir/$executable ]]; then
            printf '%s\n' "$basedir/$executable"
            return 0
        fi
    done
    return 1
}

choose() {
    local label=$1 index=1 choice item
    shift
    (( $# > 0 )) || die "No choices available for $label."
    for item in "$@"; do
        printf '  %d) %s\n' "$index" "$item" >&2
        index=$((index + 1))
    done
    read -r -p "$label: " choice || die "No selection supplied."
    [[ $choice =~ ^[1-9][0-9]{0,5}$ ]] && (( choice <= $# )) ||
        die "Select a listed number."
    printf '%s\n' "${!choice}"
}

lock_instances() {
    require_local_dir "$RUN_DIR"
    exec 9>"$RUN_DIR/.instances.lock"
    flock -x 9
}

# Read a key from the [mysqld] section written by 02-configure-mariadb.sh.
server_option() {
    awk -v key="$2" '
        /^[[:space:]]*\[/ { section = $0; gsub(/[[:space:]]/, "", section) }
        section == "[mysqld]" && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            sub(/^[^=]*=[[:space:]]*/, "")
            sub(/[[:space:]]+$/, "")
            if (/^".*"$/ || /^\047.*\047$/) {
                $0 = substr($0, 2, length($0) - 2)
            }
            value = $0
        }
        END { if (value != "") print value; else exit 1 }
    ' "$1"
}

select_instance() {
    local config names=()
    if [[ -n ${1:-} ]]; then
        NAME=$1
        case $NAME in
            "$ETC_DIR/"*.cnf) NAME=${NAME#"$ETC_DIR/"} ;;
            etc/*.cnf) NAME=${NAME#etc/} ;;
            ./etc/*.cnf) NAME=${NAME#./etc/} ;;
        esac
        NAME=${NAME%.cnf}
    else
        for config in "$ETC_DIR"/*.cnf; do
            names+=("$(basename -- "$config" .cnf)")
        done
        (( ${#names[@]} )) || die "Create an instance with ./02-configure-mariadb.sh first."
        NAME=$(choose "Select an instance" "${names[@]}")
    fi
    valid_name "$NAME" || die "Invalid instance name: $NAME"
    CNF="$ETC_DIR/$NAME.cnf"
    [[ -f $CNF && ! -L $CNF ]] || die "Configuration not found: $CNF"
    SOCKET="$RUN_DIR/$NAME.sock"
    PID_FILE="$RUN_DIR/$NAME.pid"
    LAUNCH_PID="$RUN_DIR/$NAME.launch"
}

check_instance_conflicts() {
    local config other_data other_port
    for config in "$ETC_DIR"/*.cnf; do
        [[ $config != "$CNF" ]] || continue
        other_data=$(server_option "$config" datadir) ||
            die "Missing datadir in $config."
        other_port=$(server_option "$config" port) ||
            die "Missing port in $config."
        [[ $other_data != "$DATADIR" ]] || die "Data directory already used by $config."
        [[ $other_port != "$PORT" ]] || die "Port $PORT already used by $config."
    done
}

load_instance() {
    BASEDIR=$(server_option "$CNF" basedir) || die "Missing basedir in $CNF."
    DATADIR=$(server_option "$CNF" datadir) || die "Missing datadir in $CNF."
    PORT=$(server_option "$CNF" port) || die "Missing port in $CNF."
    ERROR_LOG=$(server_option "$CNF" 'log[-_]error') || die "Missing log_error in $CNF."
    [[ ${BASEDIR%/*} == "$INSTALL_DIR" && ! -L $BASEDIR ]] ||
        die "The basedir must point to an installed MariaDB version under $INSTALL_DIR."
    SERVER=$(runtime_executable "$BASEDIR" bin/mariadbd bin/mysqld) ||
        die "MariaDB server executable not found under $BASEDIR/bin."
    [[ ${DATADIR%/*} == "$DATA_DIR" && ! -L $DATADIR ]] && valid_name "${DATADIR##*/}" ||
        die "Choose a data directory directly under $DATA_DIR."
    [[ ${ERROR_LOG%/*} == "$LOG_DIR" && ! -L $ERROR_LOG && ${ERROR_LOG##*/} == *.err ]] &&
        valid_name "$(basename -- "$ERROR_LOG" .err)" || die "Choose an error log under $LOG_DIR."
    valid_port "$PORT" || die "Invalid port in $CNF."
}

# Run under the instance lock and publish only a successfully bootstrapped directory.
initialize_datadir() (
    local bootstrap staging
    require_local_dir "$DATA_DIR"
    [[ ! -f $DATADIR/mysql/global_priv.frm ]] || return 0
    [[ ! -e $DATADIR || -d $DATADIR ]] || die "Expected a data directory: $DATADIR"
    if [[ -d $DATADIR && -n $(find "$DATADIR" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        die "Data directory is nonempty and has no MariaDB system tables: $DATADIR"
    fi
    bootstrap=$(runtime_executable "$BASEDIR" scripts/mariadb-install-db scripts/mysql_install_db) ||
        die "Database initialization script missing from $BASEDIR/scripts."
    staging=$(mktemp -d "$DATA_DIR/.bootstrap.XXXXXXXX")
    trap 'rm -rf -- "$staging"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf 'Initializing %s\n' "$DATADIR"
    "$bootstrap" --no-defaults --basedir="$BASEDIR" \
        --datadir="$staging" --auth-root-authentication-method=socket \
        --auth-root-socket-user="$(id -un)" --skip-test-db --skip-name-resolve ||
        die "Initialization failed for $NAME."
    [[ -f $staging/mysql/global_priv.frm ]] || die "MariaDB system tables were not created."
    mv -T -- "$staging" "$DATADIR"
)

# A reused PID must never let a stale launch file target a different process.
instance_pid() {
    local state_file pid cmdline
    for state_file in "$LAUNCH_PID" "$PID_FILE"; do
        [[ -f $state_file ]] && read -r pid 2>/dev/null < "$state_file" || continue
        [[ $pid =~ ^[1-9][0-9]*$ && -O /proc/$pid/cmdline ]] || continue
        cmdline=$(tr '\000' '\n' 2>/dev/null < "/proc/$pid/cmdline") || continue
        [[ $cmdline == "$INSTALL_DIR/"*/bin/mariadbd$'\n'"--defaults-file=$CNF" ||
           $cmdline == "$INSTALL_DIR/"*/bin/mysqld$'\n'"--defaults-file=$CNF" ]] || continue
        printf '%s\n' "$pid"
        return 0
    done
    return 1
}
