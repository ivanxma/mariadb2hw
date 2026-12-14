#!/usr/bin/env bash
set +x
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf "Usage: %s [INSTANCE | etc/INSTANCE.cnf]\nCreates the MariaDB administrator 'myroot'@'%%' on a running instance.\n" "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [INSTANCE | etc/INSTANCE.cnf]"
require_linux
select_instance "${1:-}"
load_instance
sql_client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) || die "SQL client missing from $BASEDIR/bin."
[[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mariadb.sh first."
client=("$sql_client" --no-defaults --protocol=socket "--socket=$SOCKET" "--user=$(id -un)"
    --batch --skip-column-names --connect-timeout=5 --skip-reconnect)

network=$("${client[@]}" --execute "SELECT COALESCE(NULLIF(@@GLOBAL.bind_address, ''), '0.0.0.0'), @@GLOBAL.skip_networking") ||
    die "Could not read network settings using the instance owner's socket account."
IFS=$'\t' read -r bind_address skip_networking <<< "$network"
case $bind_address in
    127.*|::1|localhost) die "Remote TCP is disabled on $NAME. Set bind-address in $CNF and restart the instance." ;;
esac
[[ $skip_networking == 0 ]] || die "Enable TCP networking on $NAME and restart the instance."

existing=$("${client[@]}" --execute "SELECT COUNT(*) FROM mysql.user WHERE User = 'myroot' AND Host = '%'") ||
    die "Could not check whether 'myroot'@'%' exists."
[[ $existing == 0 ]] || die "Account 'myroot'@'%' already exists on $NAME."
command -v python3 >/dev/null || die "Install python3 to prepare the password for MariaDB."

unset password confirmation
IFS= read -r -s -p "Password for 'myroot'@'%': " password || die "No password supplied."
printf '\n' >&2
[[ -n $password ]] || die "Enter a nonempty password."
IFS= read -r -s -p 'Confirm password: ' confirmation || die "No password confirmation supplied."
printf '\n' >&2
[[ $password == "$confirmation" ]] || die "Passwords do not match."

# mysql_native_password on MariaDB 10.4 accepts a double-SHA1 hash. Pass only
# the hash to SQL, so the plaintext password stays out of arguments and logs.
password_hash=$(printf '%s' "$password" | python3 -c \
    'import hashlib, sys; print("*" + hashlib.sha1(hashlib.sha1(sys.stdin.buffer.read()).digest()).hexdigest().upper())')
unset password confirmation

# Leave a partially provisioned account locked if a grant fails.
"${client[@]}" <<SQL || die "Could not finish provisioning 'myroot'@'%' on $NAME. Check the server error above."
CREATE USER 'myroot'@'%' IDENTIFIED VIA mysql_native_password USING '$password_hash' ACCOUNT LOCK;
GRANT ALL PRIVILEGES ON *.* TO 'myroot'@'%' WITH GRANT OPTION;
ALTER USER 'myroot'@'%' ACCOUNT UNLOCK;
SQL
unset password_hash
printf "Created 'myroot'@'%%' on %s with global privileges and GRANT OPTION.\n" "$NAME"
printf 'From a client, connect to the server IPv4 address on TCP port %s as myroot.\n' "$PORT"
