#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"
source "$ROOT/lib/mariadb-tcp.sh"

usage() {
    printf 'Usage: %s [--native|--row] [OPTIONS] [IP:PORT|INSTANCE] [FILE:POSITION]\n' "$0"
    printf 'For TCP, use --source-user USER and optionally --source-version VERSION or --source-ssl-ca FILE.\n'
    printf 'Pass FILE:POSITION on the first run, then omit it to resume the saved position.\n'
    printf 'MySQL SQL export requires statement events. Use --native for MariaDB binlog replay.\n'
    printf 'For a new --row stream pass --tables and a starting position. Resume with the same stream name.\n'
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
stream_name=
table_selection=
partition_ddl=0
source_user= source_version= source_ca=
positionals=()
while (( $# )); do
    case $1 in
        --partition-ddl) [[ $mode == row ]] || die '--partition-ddl requires --row.'; partition_ddl=1 ;;
        --stream|--tables|--source-user|--source-version|--source-ssl-ca)
            (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "Missing value for $1."
            case $1 in
                --stream) [[ $mode == row ]] && valid_name "$2" || die 'Use a valid stream name with --row.'; stream_name=$2 ;;
                --tables) [[ $mode == row ]] || die '--tables requires --row.'; table_selection=$2 ;;
                --source-user) source_user=$2 ;;
                --source-version) source_version=$2 ;;
                --source-ssl-ca) source_ca=$2 ;;
            esac
            shift ;;
        --*) die "Unknown option: $1" ;;
        *) positionals+=("$1") ;;
    esac
    shift
done
set -- "${positionals[@]}"
(( $# <= 2 )) || die "$(usage)"
explicit_position=${2:-}

require_linux
remote=false
if [[ ${1:-} == *:* ]]; then
    remote=true
    parse_source_endpoint "$1"
    NAME=$SOURCE_KEY
    BASEDIR=$(select_mariadb_client_runtime "$source_version")
    [[ -n $BASEDIR ]] || die 'Install a local MariaDB client runtime with ./01-install-mariadb.sh first.'
    read_source_password
    mariadb_tcp_options
    export MYSQL_PWD="$MARIADB_PASSWORD"
    connection=(--protocol=tcp "${source_connection[@]}" "${source_tls[@]}")
else
    [[ -z $source_user && -z $source_version && -z $source_ca ]] || die 'TCP source options require IP:PORT.'
    select_instance "${1:-}"
    load_instance
    [[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mariadb.sh first."
    connection=(--protocol=socket "--socket=$SOCKET" "--user=$(id -un)")
fi
sql_client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) ||
    die "SQL client missing from $BASEDIR/bin."
binlog_tool=$(runtime_executable "$BASEDIR" bin/mariadb-binlog bin/mysqlbinlog) ||
    die "Binary log reader missing from $BASEDIR/bin."
client=("$sql_client" --no-defaults "${connection[@]}"
    --batch --skip-column-names --raw --connect-timeout=5 --skip-reconnect)

export LC_ALL=C
require_local_dir "$LOG_DIR"
require_local_dir "$LOG_DIR/binlog"
require_local_dir "$LOG_DIR/binlog/$NAME"
output_dir="$LOG_DIR/binlog/$NAME/$mode"
require_local_dir "$output_dir"
if [[ -n $stream_name ]]; then
    output_dir="$output_dir/stream-$stream_name"
    require_local_dir "$output_dir"
fi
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

if [[ $mode == row ]]; then
    if [[ -n ${latest:-} ]]; then
        [[ -f $latest/schema.json ]] ||
            die 'This stream contains legacy row batches. Use --stream NAME and --tables at a reconciled position.'
        prior_schema="$latest/schema.json"
    else
        [[ -n $table_selection ]] || die 'For the first row export, supply --tables SCHEMA.TABLE,...'
        prior_schema=/dev/null
    fi
    # Read the schema before the end coordinate so a concurrent DDL is inside
    # the range and will cause the row decoder to stop.
    row_schema=$(python3 "$ROOT/lib/row-schema.py" capture "$prior_schema" "$table_selection" "${client[@]}") ||
        die 'Cannot capture the source row schema. Checkpoint unchanged.'
fi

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

log_names=()
end_found=false
while IFS=$'\t' read -r file _; do
    if (( ${#log_names[@]} == 0 )) && [[ $file != "$start_file" ]]; then
        [[ $file != "$stop_file" ]] || break
        continue
    fi
    valid_log_name "$file" || die "Unexpected binary log filename: $file."
    log_names+=("$file")
    if [[ $file == "$stop_file" ]]; then
        end_found=true
        break
    fi
done <<< "$log_list"
[[ $end_found == true ]] ||
    die "The starting or ending log is unavailable. Check the retained logs with SHOW BINARY LOGS."
staging=$(mktemp -d "$output_dir/.pending.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $remote == true ]]; then
    source_dir="$staging/raw"
    mkdir -- "$source_dir"
    "$binlog_tool" --no-defaults "${connection[@]}" --verify-binlog-checksum \
        --read-from-remote-server --raw "--result-file=$source_dir/" "${log_names[@]}" ||
        die 'Could not fetch retained MariaDB binlogs. Checkpoint unchanged.'
fi
files=() identities=()
for file in "${log_names[@]}"; do
    path="$source_dir/$file"
    [[ -f $path && -r $path ]] || die "Binary log is missing or unreadable: $path."
    files+=("$path")
    if [[ $remote == false ]]; then
        identity=$(stat -Lc '%d:%i:%W' -- "$path")
        identities+=("$identity")
    fi
done
if [[ $remote == true ]]; then
    identity=$(python3 "$ROOT/lib/binlog-file-id.py" "${files[0]}" "$start_pos")
    identities+=("$identity")
fi
[[ -z $saved_identity || $saved_identity == "${identities[0]}" ]] ||
    die "The checkpoint's log file has been replaced. Supply a new FILE:POSITION to restart."
start_size=$(stat -Lc '%s' -- "${files[0]}")
stop_size=$(stat -Lc '%s' -- "${files[${#files[@]}-1]}")
(( start_pos <= start_size && stop_pos <= stop_size )) ||
    die "A binary log position is beyond the readable file size."
if [[ $start_file == "$stop_file" ]]; then
    (( start_pos <= stop_pos )) || die "The start position is ahead of the server's current position."
fi
if [[ $remote == true ]]; then
    # Raw retrieval downloads complete files. Pin the last file to the SQL snapshot.
    truncate -s "$stop_pos" -- "${files[${#files[@]}-1]}"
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
mkdir -- "$staging/load"
reader=("$binlog_tool" --no-defaults --verify-binlog-checksum "--local-load=$staging/load"
    "--start-position=$start_pos" "--stop-position=$stop_pos")

if [[ $mode == row ]]; then
    printf '%s\n' "$row_schema" > "$staging/schema.json"
    if [[ $start != "$stop" ]]; then
        ROW_PARTITION_DDL=$partition_ddl python3 "$ROOT/lib/row-binlog.py" "$staging/schema.json" "$start_pos" "$stop_pos" \
            "${files[@]}" > "$staging/dump.sql" ||
            die 'Row export failed. Checkpoint unchanged.'
        read -r stop < "$staging/decoded-stop"
        rm -- "$staging/decoded-stop"
    else
        : > "$staging/dump.sql"
    fi
    printf '%s\n' "$start" > "$staging/start"
    batch_kind=row
    [[ ! -f $staging/partition.json ]] || batch_kind=partition
    printf '%s\n' "$batch_kind" > "$staging/batch-kind"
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

if [[ $remote == true ]]; then
    valid_log_name "${stop%:*}" && valid_position "${stop##*:}" || die 'Invalid decoded binlog checkpoint.'
    stop_identity=$(python3 "$ROOT/lib/binlog-file-id.py" "$source_dir/${stop%:*}" "${stop##*:}")
    rm -r -- "$source_dir"
else
    for index in "${!files[@]}"; do
        identity=$(stat -Lc '%d:%i:%W' -- "${files[index]}") ||
            die "A binary log disappeared while dumping. Checkpoint unchanged."
        [[ $identity == "${identities[index]}" ]] ||
            die "A binary log was replaced while dumping. Checkpoint unchanged."
        if [[ ${files[index]##*/} == "${stop%:*}" ]]; then
            stop_identity=$identity
            break
        fi
    done
fi
[[ -n ${stop_identity:-} ]] || die 'Could not identify the checkpoint file.'
printf '%s\n' "$stop" > "$staging/checkpoint"
printf '%s\n' "$stop_identity" > "$staging/source-id"
mv -T -- "$staging" "$output_dir/$batch"
artifact=dump.sql
[[ ! -f $output_dir/$batch/partition.json ]] || artifact=partition.json
printf 'Dumped %s through %s to %s/%s/%s\n' "$start" "$stop" "$output_dir" "$batch" "$artifact"
printf 'Next checkpoint: %s\n' "$stop"
