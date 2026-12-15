#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"
source "$ROOT/lib/employee-row-schema.sh"

usage() {
    printf 'Usage: %s INSTANCE BATCH MYSQL_VERSION HOST PORT USER [TARGET_SCHEMA]\n' "$0"
    printf 'Example: %s my10_4_13 batch-000000001 8.0.46 10.21.149.28 3306 admin\n' "$0"
}
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
(( $# == 6 || $# == 7 )) || die "$(usage)"
require_linux
instance=$1 batch=$2 version=$3 host=$4 port=$5 user=$6 schema=${7:-employees}
valid_name "$instance" || die 'Invalid source instance name.'
[[ $batch =~ ^batch-[0-9]{9}$ ]] || die 'Use a batch name such as batch-000000001.'
sequence=$((10#${batch#batch-}))
(( sequence > 0 )) || die 'Batch numbering starts at 1.'
[[ $version =~ ^8\.0\.[0-9]+$ ]] || die 'Choose an installed MySQL 8.0 client version.'
valid_port "$port" || die 'Invalid MySQL port.'
[[ $schema =~ ^[a-zA-Z0-9_]{1,64}$ && $schema != mariadb_binlog_progress ]] || die 'Invalid target schema.'
mysql=$(runtime_executable "$ROOT/mysql80/repo/mysql-$version" bin/mysql) ||
    die "MySQL client $version is missing under mysql80/repo."
directory="$LOG_DIR/binlog/$instance/row/$batch"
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
digest=$({ printf '%s\n' "$start" "$stop"; cat -- "$staging/rows.sql"; } | sha256sum)
digest=${digest%% *}
stream="$instance:$schema"

if [[ ! ${MYSQL_PWD+x} ]]; then
    read -rsp "Password for $user@$host: " MYSQL_PWD || die 'Could not read the MySQL password.'
    printf '\n' >&2
fi
export MYSQL_PWD MYSQL_TEST_LOGIN_FILE=/dev/null
client=("$mysql" --no-defaults --binary-mode --skip-reconnect --skip-force --protocol=tcp
    "--host=$host" "--port=$port" "--user=$user" --ssl-mode=REQUIRED "--database=$schema"
    --batch --skip-column-names --raw --connect-timeout=5)

table_ok=$("${client[@]}" --execute "$(employee_schema_query "$schema")")
[[ $table_ok == 1 ]] || die 'Target must have the original employees InnoDB table definition.'
triggers=$("${client[@]}" --execute "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA='$schema' AND EVENT_OBJECT_TABLE='employees'")
[[ $triggers == 0 ]] || die 'Target employees table has triggers. Apply stopped.'

"${client[@]}" <<'SQL'
CREATE DATABASE IF NOT EXISTS mariadb_binlog_progress;
CREATE TABLE IF NOT EXISTS mariadb_binlog_progress.employee_row_streams (
    stream VARCHAR(113) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    checkpoint VARCHAR(256) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    sequence_no INT UNSIGNED NOT NULL,
    digest CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    checked TINYINT NOT NULL
) ENGINE=InnoDB;
SQL
progress_table=mariadb_binlog_progress.employee_row_streams
engine=$("${client[@]}" --execute "SELECT ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA='mariadb_binlog_progress' AND TABLE_NAME='employee_row_streams'")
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

# The first update locks the stream and checks the predecessor inside the same
# transaction. Every row assertion and the new checkpoint commit together.
{
    cat <<SQL
SET SESSION sql_mode = 'STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION';
SET @employee_stream = '$stream';
START TRANSACTION;
INSERT INTO $progress_table VALUES (@employee_stream, '$start', 0, '', 1)
ON DUPLICATE KEY UPDATE stream=stream;
UPDATE $progress_table
SET checked=IF(sequence_no=$previous AND checkpoint='$start', 1, NULL),
    checkpoint='$stop', sequence_no=$sequence, digest='$digest'
WHERE stream=@employee_stream;
SQL
    cat -- "$staging/rows.sql"
    printf 'COMMIT;\n'
} > "$staging/apply.sql"
"${client[@]}" < "$staging/apply.sql" ||
    die 'Apply failed. Check the target for drift and retry the same batch. Its changes and checkpoint commit together.'
printf 'Applied %s through %s.\n' "$batch" "$stop"
