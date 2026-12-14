#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s\nCreates a new named MariaDB configuration interactively.\n' "$0"
    exit 0
fi
(( $# == 0 )) || die "Usage: $0"
require_linux

case $ROOT in
    *'"'*|*'\'*|*[[:space:]]*) die "Use a workspace path without whitespace, double quotes, or backslashes." ;;
esac

installed=()
for dir in "$INSTALL_DIR"/mariadb-*; do
    if [[ ! -L $dir ]] && runtime_executable "$dir" bin/mariadbd bin/mysqld >/dev/null; then
        installed+=("${dir##*/}")
    fi
done
(( ${#installed[@]} )) || die "Install a version with ./01-install-mariadb.sh first."

require_local_dir "$ETC_DIR"
read -r -p 'Instance name (creates etc/<name>.cnf): ' NAME || die "No instance name supplied."
valid_name "$NAME" || die "Use 1–48 letters, digits, underscores, or hyphens, starting with a letter or digit."
CNF="$ETC_DIR/$NAME.cnf"
[[ ! -e $CNF && ! -L $CNF ]] || die "Configuration already exists: $CNF"

version=$(choose "Select an installed basedir under repo/" "${installed[@]}")
BASEDIR="$INSTALL_DIR/$version"
read -r -p "Data directory name under data/ [$NAME]: " data_name || die "No data directory selection supplied."
data_name=${data_name:-$NAME}
valid_name "$data_name" || die "Use a single directory name under data/."
DATADIR="$DATA_DIR/$data_name"
[[ ! -L $DATADIR && ( ! -e $DATADIR || -d $DATADIR ) ]] ||
    die "Choose a local data directory: $DATADIR"

read -r -p 'TCP port [3306]: ' PORT || die "No port selection supplied."
PORT=${PORT:-3306}
valid_port "$PORT" || die "Enter a port from 1 to 65535."
read -r -p 'Bind IPv4 address [0.0.0.0]: ' bind_address || die "No bind address supplied."
bind_address=${bind_address:-0.0.0.0}
valid_ipv4 "$bind_address" || die "Enter an IPv4 address, such as 0.0.0.0 or 127.0.0.1."
read -r -p 'Enable binary logging? [y/N]: ' enable_binlog || die "No binary logging selection supplied."
case $enable_binlog in
    y|Y|yes|YES) binlog="log_bin=\"$DATADIR/mariadb-bin\"" ;;
    ''|n|N|no|NO) binlog=skip_log_bin ;;
    *) die "Enter y or n for binary logging." ;;
esac

SOCKET="$RUN_DIR/$NAME.sock"
PID_FILE="$RUN_DIR/$NAME.pid"
# Linux sockaddr_un reserves one byte for the path terminator.
LC_ALL=C
(( ${#SOCKET} <= 107 )) || die "Unix socket path is too long. Use a shorter workspace or instance name."
ERROR_LOG="$LOG_DIR/$NAME.err"

lock_instances
[[ ! -e $CNF && ! -L $CNF ]] || die "Configuration already exists: $CNF"
check_instance_conflicts
require_local_dir "$DATA_DIR"
require_local_dir "$LOG_DIR"

draft=$(mktemp "$ETC_DIR/.config.XXXXXXXX")
trap 'rm -f -- "$draft"' EXIT
cat > "$draft" <<CONFIG
# MariaDB instance: $NAME
[client]
socket="$SOCKET"
port=$PORT

[mysqld]
basedir="$BASEDIR"
datadir="$DATADIR"
socket="$SOCKET"
pid-file="$PID_FILE"
log_error="$ERROR_LOG"
bind-address=$bind_address
port=$PORT
server-id=$PORT
$binlog
CONFIG

# Publish the complete file atomically, with no overwrite.
ln -- "$draft" "$CNF"
printf 'Created %s\nInitialize with: %q %q\nStart with: %q %q\n' \
    "$CNF" "$ROOT/03-init-mariadb.sh" "$CNF" "$ROOT/04-start-mariadb.sh" "$CNF"
