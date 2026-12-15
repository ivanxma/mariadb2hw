#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"
source "$ROOT/lib/mariadb-tcp.sh"

usage() {
    printf 'Usage: %s [--stream NAME] [--partition-ddl] [--allow-partition-data-loss] IP:PORT|INSTANCE BATCH MYSQL_VERSION HOST PORT USER [TARGET_SCHEMA]\n' "$0"
    printf 'The first endpoint identifies the export directory. Only the target is contacted.\n'
}
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
stream_name=
partition_ddl=false
permit_partition_data_loss=false
while [[ ${1:-} == --* ]]; do
    case $1 in
        --stream) valid_name "${2:-}" || die 'Invalid row stream name.'; stream_name=$2; shift ;;
        --partition-ddl) partition_ddl=true ;;
        --allow-partition-data-loss) permit_partition_data_loss=true ;;
        *) die "$(usage)" ;;
    esac
    shift
done
(( $# == 6 || $# == 7 )) || die "$(usage)"
require_linux
if [[ $1 == *:* ]]; then
    parse_source_endpoint "$1"
    instance=$SOURCE_KEY
else
    valid_name "$1" || die 'Invalid source instance name.'
    instance=$1
fi
batch=$2 version=$3 host=$4 port=$5 user=$6
[[ $batch =~ ^batch-[0-9]{9}$ ]] || die 'Use a batch name such as batch-000000001.'
sequence=$((10#${batch#batch-}))
(( sequence > 0 )) || die 'Batch numbering starts at 1.'
[[ $version =~ ^8\.0\.[0-9]+$ ]] || die 'Choose an installed MySQL 8.0 client version.'
valid_port "$port" || die 'Invalid MySQL port.'
mysql=$(runtime_executable "$ROOT/mysql80/repo/mysql-$version" bin/mysql) ||
    die "MySQL client $version is missing under mysql80/repo."
directory="$LOG_DIR/binlog/$instance/row"
[[ -z $stream_name ]] || directory="$directory/stream-$stream_name"
directory="$directory/$batch"
[[ -f $directory/schema.json ]] || die 'Row batch schema manifest missing. Re-export from a reconciled position using a named stream.'
read -r start < "$directory/start" || die 'Cannot read the row batch start.'
read -r stop < "$directory/checkpoint" || die 'Cannot read the row batch checkpoint.'
for coordinate in "$start" "$stop"; do
    [[ $coordinate =~ ^[A-Za-z0-9_.-]+:[1-9][0-9]{0,17}$ ]] || die 'Invalid row batch coordinate.'
done
dump="$directory/dump.sql"
[[ -f $dump && -r $dump ]] || die 'Cannot read the row batch SQL.'
staging=$(mktemp -d)
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$dump" "$staging/rows.sql"
cp -- "$directory/schema.json" "$staging/schema.json"
digest_files=("$staging/schema.json" "$staging/rows.sql")
batch_kind=row
if [[ -e $directory/batch-kind ]]; then
    read -r batch_kind < "$directory/batch-kind" || die 'Cannot read the row batch kind.'
fi
[[ $batch_kind == row || $batch_kind == partition ]] || die 'Unrecognized row batch kind.'
if [[ $batch_kind == partition ]]; then
    [[ $partition_ddl == true ]] || die 'This is a partition batch. Pass --partition-ddl to apply it.'
    [[ ! -s $staging/rows.sql ]] || die 'A partition batch cannot contain row SQL.'
    [[ -f $directory/partition.json ]] || die 'Partition batch is missing partition.json.'
    cp -- "$directory/partition.json" "$staging/partition.json"
    operation=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["action"])' "$staging/partition.json")
    if [[ $operation == drop || $operation == truncate ]]; then
        [[ $permit_partition_data_loss == true ]] ||
            die 'DROP and TRUNCATE PARTITION require --allow-partition-data-loss.'
    fi
    digest_files+=("$staging/partition.json")
elif [[ -e $directory/partition.json ]]; then
    die 'A row batch cannot contain partition DDL.'
fi
schema=${7:-$(python3 "$ROOT/lib/row-schema.py" database "$staging/schema.json" '')}
[[ $schema =~ ^[a-zA-Z0-9_]{1,64}$ && $schema != mariadb_binlog_progress ]] || die 'Invalid target schema.'
digest=$({ printf '%s\n' "$start" "$stop"; cat -- "${digest_files[@]}"; } | sha256sum)
digest=${digest%% *}
stream="$instance:$stream_name:$schema"

if [[ ! ${MYSQL_PWD+x} ]]; then
    read -rsp "Password for $user@$host: " MYSQL_PWD || die 'Could not read the MySQL password.'
    printf '\n' >&2
fi
export MYSQL_PWD MYSQL_TEST_LOGIN_FILE=/dev/null
client=("$mysql" --no-defaults --binary-mode --skip-reconnect --skip-force --protocol=tcp
    "--host=$host" "--port=$port" "--user=$user" --ssl-mode=REQUIRED "--database=$schema"
    --batch --skip-column-names --raw --connect-timeout=5)

python3 "$ROOT/lib/row-schema.py" verify "$staging/schema.json" "$schema" "${client[@]}" ||
    die 'Target does not match the exported row schema.'

"${client[@]}" <<'SQL'
CREATE DATABASE IF NOT EXISTS mariadb_binlog_progress;
CREATE TABLE IF NOT EXISTS mariadb_binlog_progress.row_streams (
    stream VARCHAR(162) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    checkpoint VARCHAR(256) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    sequence_no INT UNSIGNED NOT NULL,
    digest CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    checked TINYINT NOT NULL
) ENGINE=InnoDB;
SQL
progress_table=mariadb_binlog_progress.row_streams
engine=$("${client[@]}" --execute "SELECT ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA='mariadb_binlog_progress' AND TABLE_NAME='row_streams'")
[[ $engine == InnoDB ]] || die 'The target checkpoint table must use InnoDB.'
progress=$("${client[@]}" --execute "SELECT checkpoint, sequence_no, digest FROM $progress_table WHERE stream='$stream'")
if [[ $progress == "$stop"$'\t'"$sequence"$'\t'"$digest" ]]; then
    printf '%s already applied through %s.\n' "$batch" "$stop"
    exit 0
fi
previous=$((sequence - 1))
if [[ -z $progress ]]; then
    (( sequence == 1 )) || die 'No HeatWave checkpoint. Load batch-000000001 from a reconciled baseline first.'
else
    IFS=$'\t' read -r target_position target_sequence _ <<< "$progress"
    [[ $target_position == "$start" && $target_sequence == "$previous" ]] ||
        die "Target checkpoint is batch $target_sequence at $target_position. This batch does not follow it."
fi

if [[ -f $staging/partition.json ]]; then
    python3 "$ROOT/lib/apply-partition-ddl.py" "$staging/partition.json" "$staging/schema.json" \
        "$schema" "$stream" "$start" "$stop" "$sequence" "$digest" "${client[@]}" ||
        die 'Partition batch did not advance the checkpoint. Retry the same batch after checking the reported state.'
    exit 0
fi

# The first update locks the stream and checks the predecessor inside the same
# transaction. Every row assertion and the new checkpoint commit together.
{
    cat <<SQL
SET SESSION sql_mode = 'STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION,NO_AUTO_VALUE_ON_ZERO';
SET SESSION time_zone = '+00:00';
SET @row_stream = '$stream';
START TRANSACTION;
INSERT INTO $progress_table VALUES (@row_stream, '$start', 0, '', 1)
ON DUPLICATE KEY UPDATE stream=stream;
UPDATE $progress_table
SET checked=IF(sequence_no=$previous AND checkpoint='$start', 1, NULL),
    checkpoint='$stop', sequence_no=$sequence, digest='$digest'
WHERE stream=@row_stream;
SQL
    cat -- "$staging/rows.sql"
    printf 'COMMIT;\n'
} > "$staging/apply.sql"
"${client[@]}" < "$staging/apply.sql" ||
    die 'Apply failed. Check the target for drift and retry the same batch. Its changes and checkpoint commit together.'
printf 'Applied %s through %s.\n' "$batch" "$stop"
