#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

usage() {
    printf 'Usage: %s [--native|--row] [INSTANCE] [FILE:POSITION]\n' "$0"
    printf 'Pass FILE:POSITION on the first run, then omit it to resume the saved position.\n'
    printf 'MySQL SQL export requires statement events. Use --native for MariaDB binlog replay.\n'
    printf 'Use --row to export employees.employees row events for ./09-load-row-binlog.sh.\n'
}
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
mode=mysql
if [[ ${1:-} == --native || ${1:-} == --row ]]; then
    mode=${1#--}
    shift
fi
(( $# <= 2 )) || die "$(usage)"
explicit_position=${2:-}

require_linux
select_instance "${1:-}"
load_instance
[[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mariadb.sh first."
sql_client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) ||
    die "SQL client missing from $BASEDIR/bin."
binlog_tool=$(runtime_executable "$BASEDIR" bin/mariadb-binlog bin/mysqlbinlog) ||
    die "Binary log reader missing from $BASEDIR/bin."
client=("$sql_client" --no-defaults --protocol=socket "--socket=$SOCKET" "--user=$(id -un)"
    --batch --skip-column-names --raw --connect-timeout=5 --skip-reconnect)

export LC_ALL=C
require_local_dir "$LOG_DIR"
require_local_dir "$LOG_DIR/binlog"
require_local_dir "$LOG_DIR/binlog/$NAME"
output_dir="$LOG_DIR/binlog/$NAME/$mode"
require_local_dir "$output_dir"
exec 9>"$output_dir/.lock"
flock -x 9

batches=("$output_dir"/batch-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
sequence=1
saved_identity=
if (( ${#batches[@]} )); then
    [[ $mode != row || -z $explicit_position ]] ||
        die 'Row export already has a checkpoint. Omit FILE:POSITION to resume.'
    latest=${batches[${#batches[@]}-1]}
    sequence=$((10#${latest##*-} + 1))
    if [[ -z $explicit_position ]]; then
        read -r start < "$latest/checkpoint" || die "Cannot read $latest/checkpoint."
        read -r saved_identity < "$latest/source-id" || die "Cannot read $latest/source-id."
    fi
fi
start=${explicit_position:-${start:-}}

settings=$("${client[@]}" --execute 'SELECT @@GLOBAL.log_bin, @@GLOBAL.log_bin_basename') ||
    die "Could not read binary log settings from $NAME."
IFS=$'\t' read -r enabled source_prefix <<< "$settings"
[[ $enabled == 1 && $source_prefix == /* ]] ||
    die "Enable file-based binary logging for $NAME and restart the instance."
prefix=${source_prefix##*/}
source_dir=${source_prefix%/*}

status=$("${client[@]}" --execute 'SHOW MASTER STATUS') || die "Could not get the current binary log position."
IFS=$'\t' read -r stop_file stop_pos _ <<< "$status"
log_list=$("${client[@]}" --execute 'SHOW BINARY LOGS') || die "Could not list binary logs."
oldest=${log_list%%$'\t'*}
[[ -n $start ]] || die "No checkpoint for $NAME. Supply FILE:POSITION, for example $oldest:4."

valid_log_name() {
    [[ $1 == "$prefix".* && ${1#"$prefix".} =~ ^[0-9]+$ &&
       $1 =~ ^[A-Za-z0-9_.-]+$ ]]
}
valid_position() {
    [[ $1 =~ ^[1-9][0-9]{0,17}$ ]] && (( $1 >= 4 ))
}
start_file=${start%:*}
start_pos=${start##*:}
[[ $start == "$start_file:$start_pos" ]] && valid_log_name "$start_file" && valid_position "$start_pos" ||
    die "Use a position in FILE:POSITION format, for example $oldest:4."
valid_log_name "$stop_file" && valid_position "$stop_pos" ||
    die "The server returned an invalid binary log position."

files=()
identities=()
end_found=false
while IFS=$'\t' read -r file _; do
    if (( ${#files[@]} == 0 )) && [[ $file != "$start_file" ]]; then
        [[ $file != "$stop_file" ]] || break
        continue
    fi
    valid_log_name "$file" || die "Unexpected binary log filename: $file."
    path="$source_dir/$file"
    [[ -f $path && -r $path ]] || die "Binary log is missing or unreadable: $path."
    identity=$(stat -Lc '%d:%i:%W' -- "$path")
    files+=("$path")
    identities+=("$identity")
    if [[ $file == "$stop_file" ]]; then
        end_found=true
        break
    fi
done <<< "$log_list"
[[ $end_found == true ]] ||
    die "The starting or ending log is unavailable. Check the retained logs with SHOW BINARY LOGS."
[[ -z $saved_identity || $saved_identity == "${identities[0]}" ]] ||
    die "The checkpoint's log file has been replaced. Supply a new FILE:POSITION to restart."
start_size=$(stat -Lc '%s' -- "${files[0]}")
stop_size=$(stat -Lc '%s' -- "${files[${#files[@]}-1]}")
(( start_pos <= start_size && stop_pos <= stop_size )) ||
    die "A binary log position is beyond the readable file size."
if [[ $start_file == "$stop_file" ]]; then
    (( start_pos <= stop_pos )) || die "The start position is ahead of the server's current position."
fi
stop="$stop_file:$stop_pos"
if [[ $start == "$stop" && -z $explicit_position ]]; then
    printf 'No new events. Checkpoint remains %s.\n' "$stop"
    exit 0
fi
if [[ -n $explicit_position ]] && (( start_pos > 4 && start_pos < start_size )); then
    event=$("${client[@]}" --execute "SHOW BINLOG EVENTS IN '$start_file' FROM $start_pos LIMIT 1") ||
        die "Cannot read an event at $start."
    IFS=$'\t' read -r _ position _ <<< "$event"
    [[ $position == "$start_pos" ]] || die "The start position is not a binary log event boundary."
fi

(( sequence <= 999999999 )) || die "The batch sequence is exhausted."
printf -v batch 'batch-%09d' "$sequence"
staging=$(mktemp -d "$output_dir/.pending.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -- "$staging/load"
reader=("$binlog_tool" --no-defaults --verify-binlog-checksum "--local-load=$staging/load"
    "--start-position=$start_pos" "--stop-position=$stop_pos")

if [[ $mode == row ]]; then
    source "$ROOT/lib/employee-row-schema.sh"
    schema_ok=$("${client[@]}" --execute "$(employee_schema_query employees)")
    [[ $schema_ok == 1 ]] || die 'The row exporter requires the original employees.employees InnoDB schema.'
    if [[ $start != "$stop" ]]; then
        python3 "$ROOT/lib/employee-row-binlog.py" "$start_pos" "$stop_pos" "${files[@]}" > "$staging/dump.sql" ||
            die 'Row export failed. Checkpoint unchanged.'
    else
        : > "$staging/dump.sql"
    fi
    printf '%s\n' "$start" > "$staging/start"
elif [[ $start == "$stop" ]]; then
    : > "$staging/dump.sql"
elif [[ $mode == mysql ]]; then
    python3 "$ROOT/lib/binlog-to-mysql.py" --check "$start_pos" "$stop_pos" "${files[@]}" ||
        die "This range cannot be exported as MySQL statement SQL. Checkpoint unchanged. Changing the source binlog format only affects future events."
    "${reader[@]}" --base64-output=never "${files[@]}" |
        python3 "$ROOT/lib/binlog-to-mysql.py" "$staging" > "$staging/dump.sql" ||
        die "Could not produce MySQL SQL from this range. Use statement events. Checkpoint unchanged."
else
    "${reader[@]}" "${files[@]}" > "$staging/dump.sql" ||
        die "Binary log dump failed. Checkpoint unchanged."
fi
load_files=("$staging/load"/*)
(( ${#load_files[@]} == 0 )) ||
    die "This range needs LOAD DATA side files. A standalone SQL dump was not published."
rmdir -- "$staging/load"

for index in "${!files[@]}"; do
    identity=$(stat -Lc '%d:%i:%W' -- "${files[index]}") ||
        die "A binary log disappeared while dumping. Checkpoint unchanged."
    [[ $identity == "${identities[index]}" ]] ||
        die "A binary log was replaced while dumping. Checkpoint unchanged."
done
printf '%s\n' "$stop" > "$staging/checkpoint"
printf '%s\n' "${identities[${#identities[@]}-1]}" > "$staging/source-id"
mv -T -- "$staging" "$output_dir/$batch"
printf 'Dumped %s through %s to %s/%s/dump.sql\n' "$start" "$stop" "$output_dir" "$batch"
printf 'Next checkpoint: %s\n' "$stop"
