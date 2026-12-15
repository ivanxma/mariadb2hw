# Sourced after mariadb-common.sh by scripts that accept a TCP source.

parse_source_endpoint() {
    local endpoint=$1 key
    if [[ $endpoint =~ ^\[([0-9A-Fa-f:.]+)\]:([0-9]+)$ ]]; then
        SOURCE_HOST=$(python3 -c 'import ipaddress,sys; print(ipaddress.IPv6Address(sys.argv[1]))' "${BASH_REMATCH[1]}") ||
            die 'Invalid IPv6 source address.'
        SOURCE_PORT=${endpoint##*:}
    elif [[ $endpoint =~ ^([A-Za-z0-9][A-Za-z0-9.-]{0,252}):([0-9]+)$ ]]; then
        SOURCE_HOST=${BASH_REMATCH[1],,}
        SOURCE_PORT=${BASH_REMATCH[2]}
    else
        die 'Use a source endpoint in IP:PORT or HOST:PORT format. Put IPv6 addresses in brackets.'
    fi
    valid_port "$SOURCE_PORT" || die 'Invalid MariaDB source port.'
    if valid_ipv4 "$SOURCE_HOST"; then
        SOURCE_KEY="tcp-${SOURCE_HOST//./-}-$SOURCE_PORT"
    else
        key=$(printf '%s\n' "$SOURCE_HOST:$SOURCE_PORT" | sha256sum)
        SOURCE_KEY="tcp-$SOURCE_PORT-${key:0:24}"
    fi
}

select_mariadb_client_runtime() {
    local version=${1:-} candidate candidates=("$INSTALL_DIR"/mariadb-*)
    if [[ -z $version ]]; then
        for candidate in "${candidates[@]}"; do
            [[ -d $candidate && ! -L $candidate ]] || continue
            runtime_executable "$candidate" bin/mariadb bin/mysql >/dev/null || continue
            printf '%s\n' "$candidate"
        done | LC_ALL=C sort -V | tail -1
        return
    fi
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use a MariaDB version in X.Y.Z format.'
    candidate="$INSTALL_DIR/mariadb-$version"
    [[ -d $candidate && ! -L $candidate ]] || die "MariaDB client runtime not found: $candidate"
    printf '%s\n' "$candidate"
}

read_source_password() {
    [[ -n ${source_user:-} ]] || die 'Specify the MariaDB login with --source-user USER.'
    if [[ ! ${MARIADB_PASSWORD+x} ]]; then
        read -rsp "MariaDB password for $source_user@$SOURCE_HOST:$SOURCE_PORT: " MARIADB_PASSWORD ||
            die 'Could not read the MariaDB password.'
        printf '\n' >&2
    fi
}

mariadb_tcp_options() {
    source_connection=("--host=$SOURCE_HOST" "--port=$SOURCE_PORT" "--user=$source_user")
    source_tls=()
    if [[ -n $source_ca ]]; then
        [[ -f $source_ca && -r $source_ca ]] || die 'Cannot read the source CA file.'
        source_tls=(--ssl "--ssl-ca=$source_ca" --ssl-verify-server-cert)
    fi
}
