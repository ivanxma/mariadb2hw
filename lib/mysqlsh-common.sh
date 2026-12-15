# Sourced after mariadb-common.sh.
select_mysqlsh() {
    local version=${1:-} newest
    local installations=("$INSTALL_DIR"/mysql-shell-*/bin/mysqlsh)
    if [[ -z $version ]]; then
        (( ${#installations[@]} )) || die 'Install MySQL Shell with ./10-install-mysqlsh.sh first.'
        newest=$(printf '%s\n' "${installations[@]}" | LC_ALL=C sort -V | tail -1)
        version=${newest#"$INSTALL_DIR/mysql-shell-"}
        version=${version%/bin/mysqlsh}
    fi
    [[ $version =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || die 'Invalid MySQL Shell version.'
    MYSQLSH=$(runtime_executable "$INSTALL_DIR/mysql-shell-$version" bin/mysqlsh) ||
        die "MySQL Shell $version is missing under $INSTALL_DIR."
}

valid_threads() {
    [[ $1 =~ ^[1-9][0-9]{0,2}$ ]]
}
