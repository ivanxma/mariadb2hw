#!/usr/bin/env bash
set +x
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mysql-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf "Usage: %s [INSTANCE | etc/INSTANCE.cnf]\nCreates 'myroot'@'%%' on a running MySQL instance.\n" "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [INSTANCE | etc/INSTANCE.cnf]"
require_linux
select_instance "${1:-}"
load_instance
[[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mysql.sh first."
case $(server_option "$CNF" 'bind[-_]address') in
    127.*|::1|localhost) die "Set a network bind-address in $CNF and restart MySQL before provisioning remote access." ;;
esac

# Use only generated SQL-safe characters.
password=$(openssl rand -hex 24)
password+="Aa7!"
printf 'Enter the current MySQL root password for %s when prompted.\n' "$NAME"
"${client[@]}" --batch <<SQL || die "Could not finish provisioning 'myroot'@'%' on $NAME."
CREATE USER 'myroot'@'%' IDENTIFIED WITH caching_sha2_password BY '$password' ACCOUNT LOCK;
GRANT ALL PRIVILEGES ON *.* TO 'myroot'@'%' WITH GRANT OPTION;
ALTER USER 'myroot'@'%' ACCOUNT UNLOCK;
SQL
printf "Created 'myroot'@'%%' on %s (TCP %s). Save this generated password: %s\n" "$NAME" "$PORT" "$password"
unset password
