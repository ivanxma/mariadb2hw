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
load_instance
check_instance_conflicts

require_local_dir "$DATA_DIR"
if [[ -f $DATADIR/mysql.ibd ]]; then
    printf 'MySQL database files already exist at %s\n' "$DATADIR"
    exit 0
fi
[[ ! -e $DATADIR || -d $DATADIR ]] || die "Expected a data directory: $DATADIR"
if [[ -d $DATADIR && -n $(find "$DATADIR" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    die "Data directory is nonempty and has no MySQL system tables: $DATADIR"
fi

require_local_dir "$LOG_DIR"
staging=$(mktemp -d "$DATA_DIR/.bootstrap.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
init_log=$(mktemp "$LOG_DIR/$NAME.initialize.XXXXXXXX")
printf 'Initializing %s from %s\n' "$DATADIR" "$CNF"
"$BASEDIR/bin/mysqld" --no-defaults --initialize "--basedir=$BASEDIR" "--datadir=$staging" \
    "--log-error=$init_log" || die "Initialization failed. See $init_log."
[[ -f $staging/mysql.ibd ]] || die "MySQL system tables were not created. See $init_log."
mv -T -- "$staging" "$DATADIR"
printf 'Initialized %s. The temporary root password is in %s\n' "$DATADIR" "$init_log"
