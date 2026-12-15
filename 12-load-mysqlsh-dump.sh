#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"
source "$ROOT/lib/mysqlsh-common.sh"

usage() {
    cat <<TEXT
Usage: $0 DUMP_DIRECTORY HOST PORT USER [OPTIONS]
  --heatwave                 Require a HeatWave-compatible dump
  --users                    Apply exported accounts and application grants
  --dry-run                  Check the load without applying it
  --progress-file FILE       Use a separate MySQL Shell load progress file
  --mysqlsh-version VERSION  Select the installed client instead of the newest
  --threads N                Parallel load threads (default 4)
  --ssl-ca FILE              Verify the server certificate and hostname with this CA
  --passwords-from-stdin     Read the target password from standard input
TEXT
}
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
(( $# >= 4 )) || die "$(usage)"
dump=$1
host=$2
port=$3
user=$4
shift 4
valid_port "$port" || die 'Invalid target port.'
[[ -f $dump/@.json && -f $dump/@.done.json ]] || die 'Supply a completed MySQL Shell dump directory.'
dump=$(cd -- "$dump" && pwd -P)
shell_version=
threads=4
ssl_ca=
progress=
options=()
password=(--password)
while (( $# )); do
    case $1 in
        --heatwave|--users|--dry-run) options+=("$1") ;;
        --passwords-from-stdin) password=(--password --passwords-from-stdin) ;;
        --mysqlsh-version|--threads|--ssl-ca|--progress-file)
            (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "Missing value for $1."
            case $1 in
                --mysqlsh-version) shell_version=$2 ;;
                --threads) threads=$2 ;;
                --ssl-ca) ssl_ca=$2 ;;
                --progress-file) progress=$2 ;;
            esac
            shift ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done
valid_threads "$threads" || die 'Choose a positive thread count from 1 to 999.'
connection=(--no-defaults --mysql "--host=$host" "--port=$port" "--user=$user")
if [[ -n $ssl_ca ]]; then
    [[ -f $ssl_ca && -r $ssl_ca ]] || die 'Cannot read the TLS CA file.'
    connection+=(--ssl-mode=VERIFY_IDENTITY "--ssl-ca=$ssl_ca")
else
    connection+=(--ssl-mode=REQUIRED)
fi
if [[ -n $progress ]]; then options+=(--progress-file "$progress"); fi

require_linux
select_mysqlsh "$shell_version"
staging=$(mktemp -d)
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
python3 "$ROOT/lib/mysqlsh-dump.py" load-command "$dump" --threads "$threads" \
    "${options[@]}" > "$staging/load.js"
"$MYSQLSH" "${connection[@]}" "${password[@]}" --js --file "$staging/load.js"
