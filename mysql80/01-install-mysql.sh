#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mysql-common.sh"

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: %s [--list | 8.0.VERSION]\n' "$0"
    exit 0
fi
(( $# <= 1 )) || die "Usage: $0 [--list | 8.0.VERSION]"
if [[ $# == 0 || $1 == --list ]]; then
    catalog=$(python3 "$ROOT/lib/releases.py")
    if [[ ${1:-} == --list ]]; then
        printf '%s\n' "$catalog"
        exit 0
    fi
    versions=()
    while IFS= read -r version; do versions+=("$version"); done <<< "$catalog"
    version=$(choose "Select a MySQL Community 8.0 version" "${versions[@]}")
else
    version=$1
fi
[[ $version =~ ^8\.0\.[0-9]+$ ]] || die "Use a MySQL Community 8.0.x version."
require_linux
require_local_dir "$INSTALL_DIR"
exec 9>"$INSTALL_DIR/.install.lock"
flock -x 9
destination="$INSTALL_DIR/mysql-$version"
if [[ ! -L $destination && -x $destination/bin/mysqld ]]; then
    printf 'MySQL %s is already installed at %s\n' "$version" "$destination"
    exit 0
fi
[[ ! -e $destination && ! -L $destination ]] || die "Install path already exists: $destination"

artifact=$(python3 "$ROOT/lib/releases.py" "$version")
read -r url checksum <<< "$artifact"
archive=${url##*/}
workdir=$(mktemp -d "$INSTALL_DIR/.install.XXXXXXXX")
trap 'rm -rf -- "$workdir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Downloading %s\n' "$archive"
curl --fail --location --silent --show-error --retry 2 --connect-timeout 15 \
    --proto '=https' --proto-redir '=https' --output "$workdir/$archive" "$url"
(
    cd -- "$workdir"
    printf '%s  %s\n' "$checksum" "$archive" | md5sum --check --strict -
)
mkdir -- "$workdir/unpacked"
tar --extract --file "$workdir/$archive" --directory "$workdir/unpacked" \
    --strip-components=1 --no-same-owner --no-same-permissions
for program in mysqld mysql mysqladmin; do
    executable="$workdir/unpacked/bin/$program"
    [[ -x $executable ]] || die "Archive is missing bin/$program."
    libraries=$(ldd "$executable") || die "Could not check $program dependencies."
    if [[ $libraries == *'not found'* ]]; then
        printf '%s\n' "$libraries" >&2
        die "Install the missing libraries, then retry. See README.md."
    fi
    "$executable" --no-defaults --version >/dev/null || die "Could not execute $program on this host."
done
mv -T -- "$workdir/unpacked" "$destination"
printf 'Installed MySQL %s at %s\n' "$version" "$destination"
