#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s [--latest|--list]\n' "$0"
    printf 'Install the newest Linux x86_64 MySQL Shell tarball listed by Oracle.\n'
    exit 0
fi
(( $# <= 1 )) && [[ ${1:---latest} == --latest || $1 == --list ]] ||
    die "Usage: $0 [--latest|--list]"
catalog=$(curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 \
    --proto '=https' --proto-redir '=https' 'https://dev.mysql.com/downloads/shell/?os=2')
release=$(python3 -c '
import re, sys
rows = re.findall(r"\((mysql-shell-([\d.]+)-linux-glibc[\d.]+-x86-64bit\.tar\.gz)\)</td>\s*<td[^>]*>\s*MD5:\s*<code[^>]*>([a-fA-F0-9]{32})</code>", sys.stdin.read())
if not rows:
    sys.exit("No Linux x86_64 MySQL Shell tarball found in the Oracle catalog")
archive, version, checksum = max(rows, key=lambda row: tuple(map(int, row[1].split("."))))
print(version, archive, checksum)
' <<< "$catalog")
read -r version archive checksum <<< "$release"
if [[ ${1:-} == --list ]]; then
    printf '%s\n' "$version"
    exit 0
fi

require_linux
require_local_dir "$INSTALL_DIR"
exec 9>"$INSTALL_DIR/.mysqlsh-install.lock"
flock -x 9
destination="$INSTALL_DIR/mysql-shell-$version"
if [[ ! -L $destination && -x $destination/bin/mysqlsh ]]; then
    printf 'MySQL Shell %s is already installed at %s\n' "$version" "$destination"
    exit 0
fi
[[ ! -e $destination && ! -L $destination ]] || die "Install path already exists: $destination"
staging=$(mktemp -d "$INSTALL_DIR/.mysqlsh.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Downloading %s\n' "$archive"
curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 \
    --proto '=https' --proto-redir '=https' --output "$staging/$archive" \
    "https://cdn.mysql.com/Downloads/MySQL-Shell/$archive"
(
    cd -- "$staging"
    printf '%s  %s\n' "$checksum" "$archive" | md5sum --check --strict -
)
mkdir -- "$staging/unpacked"
tar --extract --file "$staging/$archive" --directory "$staging/unpacked" \
    --strip-components=1 --no-same-owner --no-same-permissions
[[ -x $staging/unpacked/bin/mysqlsh ]] || die 'Archive is missing bin/mysqlsh.'
"$staging/unpacked/bin/mysqlsh" --no-defaults --version || die 'MySQL Shell could not run. Check missing shared libraries.'
mv -T -- "$staging/unpacked" "$destination"
printf 'Installed MySQL Shell at %s\n' "$destination"
