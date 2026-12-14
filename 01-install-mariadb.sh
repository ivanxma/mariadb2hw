#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

case ${1:-} in
    -h|--help)
        printf 'Usage: %s [--list | VERSION]\n' "$0"
        exit 0
        ;;
esac
(( $# <= 1 )) || die "Usage: $0 [--list | VERSION]"

if [[ $# == 0 || $1 == --list ]]; then
    archived_version=10.4.13
    command -v python3 >/dev/null || die "Install python3 to list releases."
    catalog=$(python3 "$ROOT/lib/mariadb-releases.py") ||
        die "Supply an exact archive version to install without the live menu."
    versions=()
    while IFS= read -r version; do
        [[ $version != "$archived_version" ]] || continue
        versions+=("$version")
    done <<< "$catalog"
    if [[ ${1:-} == --list ]]; then
        printf '%s\n' "${versions[@]}" "$archived_version"
        exit 0
    fi
    versions+=("$archived_version (archived)")
    printf 'Available MariaDB Community Server releases for Linux x86_64\n' >&2
    version=$(choose "Select a version" "${versions[@]}")
    version=${version%% *}
else
    version=$1
fi
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Use an exact version such as 11.4.14."
require_linux

require_local_dir "$INSTALL_DIR"
destination="$INSTALL_DIR/mariadb-$version"
exec 9>"$INSTALL_DIR/.install.lock"
flock -x 9
if [[ ! -L $destination ]] && runtime_executable "$destination" bin/mariadbd bin/mysqld >/dev/null; then
    printf 'MariaDB %s is already installed at %s\n' "$version" "$destination"
    exit 0
fi
[[ ! -e $destination && ! -L $destination ]] || die "Install path already exists: $destination"

archive="mariadb-$version-linux-systemd-x86_64.tar.gz"
base_url="https://archive.mariadb.org/mariadb-$version/bintar-linux-systemd-x86_64"
workdir=$(mktemp -d "$INSTALL_DIR/.install.XXXXXXXX")
trap 'rm -rf -- "$workdir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
download() {
    curl --fail --location --silent --show-error --retry 2 --connect-timeout 15 \
        --proto '=https' --proto-redir '=https' "$@"
}

download --output "$workdir/sha256sums.txt" "$base_url/sha256sums.txt" ||
    die "No verified x86_64 tarball found in the MariaDB archive for $version."
checksum=$(awk -v archive="$archive" '{ file = $2; sub(/^\*/, "", file); sub(/^\.\//, "", file) }
    file == archive { print $1; exit }' \
    "$workdir/sha256sums.txt")
[[ $checksum =~ ^[[:xdigit:]]{64}$ ]] || die "No SHA-256 checksum published for $archive."
printf 'Downloading MariaDB %s\n' "$version"
download --output "$workdir/$archive" "$base_url/$archive"
(
    cd -- "$workdir"
    printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check --strict -
)
mkdir -- "$workdir/unpacked"
tar --extract --gzip --file "$workdir/$archive" --directory "$workdir/unpacked" \
    --strip-components=1 --no-same-owner --no-same-permissions
staged="$workdir/unpacked"
server=$(runtime_executable "$staged" bin/mariadbd bin/mysqld) || die "Archive is missing the server."
client=$(runtime_executable "$staged" bin/mariadb bin/mysql) || die "Archive is missing the client."
admin=$(runtime_executable "$staged" bin/mariadb-admin bin/mysqladmin) || die "Archive is missing the admin client."
runtime_executable "$staged" scripts/mariadb-install-db scripts/mysql_install_db >/dev/null ||
    die "Archive is missing the database initialization script."
for executable in "$server" "$client" "$admin"; do
    libraries=$(ldd "$executable") || die "Could not check ${executable##*/} dependencies."
    if [[ $libraries == *'not found'* ]]; then
        printf '%s\n' "$libraries" >&2
        die "Install the missing Oracle Linux libraries, then retry. See README.md."
    fi
    "$executable" --no-defaults --version >/dev/null ||
        die "Could not execute ${executable##*/} on this host."
done
mv -T -- "$workdir/unpacked" "$destination"
printf 'Installed MariaDB %s at %s\n' "$version" "$destination"
