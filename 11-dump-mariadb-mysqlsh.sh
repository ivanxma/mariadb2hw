#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"
source "$ROOT/lib/mysqlsh-common.sh"
source "$ROOT/lib/mariadb-tcp.sh"

usage() {
    cat <<TEXT
Usage: $0 IP:PORT|INSTANCE DUMP_NAME [OPTIONS]
  --source-user USER           MariaDB login for a TCP source (prompts for password)
  --source-ssl-ca FILE          Verify the source certificate and hostname
  --source-version VERSION     MariaDB client version for TCP account export
  --heatwave                   Run HeatWave compatibility checks
  --target-version X.Y.Z       Defaults to 8.4.13 for HeatWave, 8.0.46 otherwise
  --strip-definers             Strip definers and set views and routines to INVOKER
  --compatibility NAME         Add a MySQL Shell compatibility option (repeatable)
  --events | --skip-events     Include events (default) or exclude them
  --triggers | --skip-triggers Include triggers (default) or exclude them
  --routines | --skip-routines Include routines (default) or exclude them
  --include-schema NAME        Limit the dump to listed schemas (repeatable)
  --include-user USER@HOST     Export a named application's account and grants (repeatable)
  --mysqlsh-version VERSION    Select the installed client instead of the newest
  --threads N                  Parallel dump threads (default 4)
TEXT
}
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
(( $# >= 2 )) || die "$(usage)"
instance=$1
name=$2
shift 2
valid_name "$name" || die 'Invalid dump directory name.'
heatwave=false
target_version=
shell_version=
source_user= source_version= source_ca=
threads=4
events=true triggers=true routines=true
compatibility=() schemas=() accounts=()
while (( $# )); do
    case $1 in
        --heatwave) heatwave=true ;;
        --strip-definers) compatibility+=(strip_definers) ;;
        --events) events=true ;;
        --skip-events) events=false ;;
        --triggers) triggers=true ;;
        --skip-triggers) triggers=false ;;
        --routines) routines=true ;;
        --skip-routines) routines=false ;;
        --target-version|--mysqlsh-version|--compatibility|--include-schema|--include-user|--threads|--source-user|--source-version|--source-ssl-ca)
            (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "Missing value for $1."
            case $1 in
                --target-version) target_version=$2 ;;
                --mysqlsh-version) shell_version=$2 ;;
                --source-user) source_user=$2 ;;
                --source-version) source_version=$2 ;;
                --source-ssl-ca) source_ca=$2 ;;
                --compatibility) [[ $2 =~ ^[a-z_]+$ ]] || die 'Invalid compatibility option.'; compatibility+=("$2") ;;
                --include-schema) schemas+=("$2") ;;
                --include-user) accounts+=("$2") ;;
                --threads) threads=$2 ;;
            esac
            shift ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done
if [[ $heatwave == true ]]; then
    target_version=${target_version:-8.4.13}
else
    target_version=${target_version:-8.0.46}
fi
[[ $target_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use a target version in X.Y.Z format.'
valid_threads "$threads" || die 'Choose a positive thread count from 1 to 999.'

require_linux
select_mysqlsh "$shell_version"
remote=false
if [[ $instance == *:* ]]; then
    remote=true
    parse_source_endpoint "$instance"
    NAME=$SOURCE_KEY
    read_source_password
    mariadb_tcp_options
    if (( ${#accounts[@]} )); then
        BASEDIR=$(select_mariadb_client_runtime "$source_version")
        [[ -n $BASEDIR ]] || die 'Install a local MariaDB client with ./01-install-mariadb.sh for account export.'
    fi
    shell_connection=("${source_connection[@]}" --password --passwords-from-stdin)
    if [[ -n $source_ca ]]; then shell_connection+=(--ssl-mode=VERIFY_IDENTITY "--ssl-ca=$source_ca"); fi
    client_connection=(--protocol=tcp "${source_connection[@]}" "${source_tls[@]}")
else
    [[ -z $source_user && -z $source_version && -z $source_ca ]] || die 'TCP source options require IP:PORT.'
    select_instance "$instance"
    load_instance
    [[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mariadb.sh first."
    source_user=$(id -un)
    shell_connection=("--socket=$SOCKET" "--user=$source_user" --no-password)
    client_connection=(--protocol=socket "--socket=$SOCKET" "--user=$source_user")
fi
require_local_dir "$LOG_DIR"
require_local_dir "$LOG_DIR/full"
require_local_dir "$LOG_DIR/full/$NAME"
output_dir="$LOG_DIR/full/$NAME"
destination="$output_dir/$name"
[[ ! -e $destination && ! -L $destination ]] || die "Dump already exists: $destination"
staging=$(mktemp -d "$output_dir/.pending.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
dump="$staging/dump"
options=(--target-version "$target_version" --threads "$threads")
if [[ $heatwave == true ]]; then options+=(--heatwave); fi
if [[ $events == true ]]; then options+=(--events); fi
if [[ $triggers == true ]]; then options+=(--triggers); fi
if [[ $routines == true ]]; then options+=(--routines); fi
for value in "${compatibility[@]}"; do options+=(--compatibility "$value"); done
for value in "${schemas[@]}"; do options+=(--include-schema "$value"); done
python3 "$ROOT/lib/mysqlsh-dump.py" dump-command "$dump" "${options[@]}" > "$staging/dump.js"
shell_command=("$MYSQLSH" --no-defaults --mysql "${shell_connection[@]}" --js --file "$staging/dump.js")
if [[ $remote == true ]]; then
    printf '%s\n' "$MARIADB_PASSWORD" | "${shell_command[@]}"
else
    "${shell_command[@]}"
fi
[[ -f $dump/@.done.json ]] || die 'MySQL Shell did not complete the dump.'
python3 "$ROOT/lib/mysqlsh-dump.py" normalize "$dump"
if (( ${#accounts[@]} )); then
    if [[ $remote == true ]]; then export MYSQL_PWD="$MARIADB_PASSWORD"; fi
    source_client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) ||
        die "SQL client missing from $BASEDIR/bin."
    accounts_json=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${accounts[@]}")
    python3 "$ROOT/lib/mysqlsh-dump.py" accounts "$dump" "$accounts_json" \
        "$source_client" --no-defaults "${client_connection[@]}" \
        --batch --skip-column-names --raw --connect-timeout=5
fi
mv -T --no-clobber -- "$dump" "$destination"
[[ ! -e $dump ]] || die "Another export published $destination first."
printf 'Full dump: %s\n' "$destination"
