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

require_local_dir() {
    [[ ! -L $1 ]] || die "Expected a directory inside the workspace: $1"
    mkdir -p -- "$1"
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
    [[ ${BASEDIR%/*} == "$INSTALL_DIR" && ! -L $BASEDIR && -x $BASEDIR/bin/mariadbd ]] ||
        die "The basedir must point to an installed MariaDB version under $INSTALL_DIR."
    [[ ${DATADIR%/*} == "$DATA_DIR" && ! -L $DATADIR ]] && valid_name "${DATADIR##*/}" ||
        die "Choose a data directory directly under $DATA_DIR."
    [[ ${ERROR_LOG%/*} == "$LOG_DIR" && ! -L $ERROR_LOG && ${ERROR_LOG##*/} == *.err ]] &&
        valid_name "$(basename -- "$ERROR_LOG" .err)" || die "Choose an error log under $LOG_DIR."
    valid_port "$PORT" || die "Invalid port in $CNF."
}

# A reused PID must never let a stale launch file target a different process.
instance_pid() {
    local state_file pid cmdline
    for state_file in "$LAUNCH_PID" "$PID_FILE"; do
        [[ -f $state_file ]] && read -r pid 2>/dev/null < "$state_file" || continue
        [[ $pid =~ ^[1-9][0-9]*$ && -O /proc/$pid/cmdline ]] || continue
        cmdline=$(tr '\000' '\n' 2>/dev/null < "/proc/$pid/cmdline") || continue
        [[ $cmdline == "$INSTALL_DIR/"*/bin/mariadbd$'\n'"--defaults-file=$CNF" ]] || continue
        printf '%s\n' "$pid"
        return 0
    done
    return 1
}
