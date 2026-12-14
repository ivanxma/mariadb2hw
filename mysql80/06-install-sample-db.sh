#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mysql-common.sh"

samples=(sakila world world_x employees)
case ${1:-} in
    --list) printf '%s\n' "${samples[@]}"; exit 0 ;;
    -h|--help)
        printf 'Usage: %s [INSTANCE] [SAMPLE]\n       %s --list\n' "$0" "$0"
        exit 0 ;;
esac
(( $# <= 2 )) || die "Usage: $0 [INSTANCE] [SAMPLE]"
sample=${2:-}
[[ -n $sample ]] || sample=$(choose "Select a sample database" "${samples[@]}")
case $sample in
    sakila)
        url=https://downloads.mysql.com/docs/sakila-db.tar.gz
        checksum=7e4ca26ed9ee0986e01a529a6010ac302db82d4dab12adf8d9e8a267ca1f67cd
        files=(sakila-schema.sql sakila-data.sql)
        probe=film ;;
    world)
        url=https://downloads.mysql.com/docs/world-db.tar.gz
        checksum=5cadb06983d0b39e5b8d42fa433f3143c91405f6c057de0932317ce73769c36d
        files=(world.sql)
        probe=city ;;
    world_x)
        url=https://downloads.mysql.com/docs/world_x-db.tar.gz
        checksum=4a6a6e7208cd3199b8b8e975785c6f8a81a06aa9a0a7bbc0fa639e607af5ed88
        files=(world_x.sql)
        probe=countryinfo ;;
    employees)
        url=https://codeload.github.com/datacharmer/test_db/tar.gz/56a76a99ec409d70764319a97fa426f7ecaa1ffe
        checksum=2b0f5412614b1e20a1228f7666a72c0a29b5bad4092b91f6cce9e2cbc8832116
        files=(employees.sql)
        probe=salaries ;;
    *) die "Unknown sample: $sample. Use $0 --list." ;;
esac

require_linux
select_instance "${1:-}"
load_instance
[[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mysql.sh first."
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cd -- "$scratch"
printf 'Downloading %s for %s\n' "$sample" "$NAME"
curl --fail --location --silent --show-error --retry 2 --connect-timeout 15 \
    --proto '=https' --proto-redir '=https' --output download "$url"
printf '%s  download\n' "$checksum" | sha256sum --check --status ||
    die "Checksum mismatch for $sample. Import stopped before any database changes."
tar -xzf download --strip-components=1 --no-same-owner --no-same-permissions

# Keep CREATE DATABASE as the first statement so a duplicate aborts the batch.
# The verified upstream dumps can contain their own schema resets.
{
    printf 'CREATE DATABASE `%s` CHARACTER SET utf8mb4;\nUSE `%s`;\n' "$sample" "$sample"
    LC_ALL=C awk '
        { upper = toupper($0) }
        upper ~ /^[[:space:]]*(\/\*![0-9]+[[:space:]]+)?(DROP|CREATE)[[:space:]]+(DATABASE|SCHEMA)[[:space:]]/ { next }
        upper ~ /^FLUSH \/\*!50503 BINARY \*\/ LOGS;/ { next }
        # Expand Employees data files so SQL errors abort the same batch.
        upper ~ /^SOURCE / {
            if ($2 !~ /^(load_[a-z0-9_]+\.dump|show_elapsed\.sql)$/) exit 1
            while ((status = (getline line < $2)) > 0) print line
            if (status < 0) exit 1
            close($2)
            next
        }
        { print }
    ' "${files[@]}"
    printf '\nSELECT COUNT(*) FROM `%s`.`%s`;\n' "$sample" "$probe"
} > import.sql

printf 'Enter the MySQL root password for %s when prompted.\n' "$NAME"
result=$("${client[@]}" --batch --skip-column-names --default-character-set=utf8mb4 < import.sql) ||
    die "Import failed. If $sample was newly created, it may contain partial data."
rows=${result##*$'\n'}
[[ $rows =~ ^[1-9][0-9]*$ ]] || die "Imported $sample but could not verify rows in $probe."
printf 'Installed %s on %s (%s rows in %s).\n' "$sample" "$NAME" "$rows" "$probe"
