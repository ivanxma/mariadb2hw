#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/mariadb-common.sh"

samples=(sakila employees world world_x menagerie classicmodels chinook northwind)
case ${1:-} in
    --list)
        printf '%s\n' "${samples[@]}"
        exit 0
        ;;
    -h|--help)
        printf 'Usage: %s [INSTANCE] [SAMPLE]\n       %s --list\n' "$0" "$0"
        exit 0
        ;;
esac
(( $# <= 2 )) || die "Usage: $0 [INSTANCE] [SAMPLE]"
sample=${2:-}
if [[ -z $sample ]]; then
    sample=$(choose "Select a sample database (Employees is also called Test_DB)" "${samples[@]}")
fi
[[ $sample != test_db ]] || sample=employees

# Pin each reviewed download. Some upstream scripts contain DROP DATABASE.
schema=$sample
case $sample in
    sakila)
        url=https://downloads.mysql.com/docs/sakila-db.tar.gz
        sha=7e4ca26ed9ee0986e01a529a6010ac302db82d4dab12adf8d9e8a267ca1f67cd
        files=(sakila-schema.sql sakila-data.sql)
        probe=film
        ;;
    employees)
        revision=56a76a99ec409d70764319a97fa426f7ecaa1ffe
        url="https://codeload.github.com/datacharmer/test_db/tar.gz/$revision"
        sha=2b0f5412614b1e20a1228f7666a72c0a29b5bad4092b91f6cce9e2cbc8832116
        files=(employees.sql)
        probe=salaries
        ;;
    world)
        url=https://downloads.mysql.com/docs/world-db.tar.gz
        sha=5cadb06983d0b39e5b8d42fa433f3143c91405f6c057de0932317ce73769c36d
        files=(world.sql)
        probe=city
        ;;
    world_x)
        url=https://downloads.mysql.com/docs/world_x-db.tar.gz
        sha=4a6a6e7208cd3199b8b8e975785c6f8a81a06aa9a0a7bbc0fa639e607af5ed88
        files=(world_x.sql)
        probe=countryinfo
        ;;
    menagerie)
        url=https://downloads.mysql.com/docs/menagerie-db.tar.gz
        sha=35dda59e028b787ed162b17f07d9f89367f9ec6395c520d2c81374b47f57641c
        files=(cr_pet_tbl.sql cr_event_tbl.sql)
        probe=event
        ;;
    classicmodels)
        url=https://www.mysqltutorial.org/wp-content/uploads/2023/10/mysqlsampledatabase.zip
        sha=bfc5e2ef11d7d51b1b78211cd85df842bffd29f032f2484319b88188b3fcaff6
        files=(mysqlsampledatabase.sql)
        probe=customers
        ;;
    chinook)
        url=https://github.com/lerocha/chinook-database/releases/download/v1.4.5/Chinook_MySql.sql
        sha=02a1835417c3ea19bff64e1d1f22be738ce51b3f88b0473c24eebff9a3ccde4b
        files=(download)
        schema=Chinook
        probe=Artist
        ;;
    northwind)
        url=https://storage.googleapis.com/google-code-archive-downloads/v2/code.google.com/northwindextended/Northwind.MySQL5.sql
        sha=dd78e660b9488bd9bc78c48d720811ef60d11e711f9dae5b13c1fd7228989d99
        files=(download)
        probe=Customers
        ;;
    *)
        die "Unknown sample: $sample. Use $0 --list."
        ;;
esac

require_linux
select_instance "${1:-}"
load_instance
sql_client=$(runtime_executable "$BASEDIR" bin/mariadb bin/mysql) || die "SQL client missing from $BASEDIR/bin."
[[ -S $SOCKET ]] || die "Start $NAME with ./04-start-mariadb.sh first."
client=("$sql_client" --no-defaults --protocol=socket "--socket=$SOCKET"
    "--user=$(id -un)" --default-character-set=utf8mb4 --connect-timeout=5 --skip-reconnect)

existing=$("${client[@]}" --batch --skip-column-names --execute \
    "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$schema'") ||
    die "Could not connect to $NAME with the instance owner's socket account."
[[ $existing == 0 ]] || die "Database $schema already exists on $NAME."

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cd -- "$scratch"
printf 'Downloading %s for %s\n' "$sample" "$NAME"
curl --fail --location --silent --show-error --retry 2 --connect-timeout 15 \
    --proto '=https' --proto-redir '=https' --output download "$url" ||
    die "Could not download $sample."
printf '%s  download\n' "$sha" | sha256sum --check --status ||
    die "Checksum mismatch for $sample. Import stopped before any database changes."

case $sample in
    sakila|employees|world|world_x|menagerie)
        tar -xzf download --strip-components=1 --no-same-owner --no-same-permissions
        ;;
    classicmodels)
        python3 -c 'import sys, zipfile; sys.stdout.buffer.write(zipfile.ZipFile("download").read("mysqlsampledatabase.sql"))' > mysqlsampledatabase.sql
        ;;
esac

# Create the target schema separately so the server rejects duplicate names
# atomically. Preserve the reviewed dump's table DDL and data.
LC_ALL=C awk -v bom=$'\xef\xbb\xbf' -v sample="$sample" '
    FNR == 1 && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    { sub(/\r$/, ""); upper = toupper($0) }
    upper ~ /^[[:space:]]*(\/\*![0-9]+[[:space:]]+)?(DROP|CREATE)[[:space:]]+(DATABASE|SCHEMA)[[:space:]]/ { next }
    upper ~ /^FLUSH \/\*!50503 BINARY \*\/ LOGS;/ { next }
    # MariaDB cannot use a generated column as a primary key. Compute it on insert.
    sample == "world_x" && /^[[:space:]]*`_id` varbinary\(32\) GENERATED ALWAYS AS / {
        sub(/GENERATED ALWAYS AS/, "NOT NULL DEFAULT")
        sub(/ STORED NOT NULL,/, ",")
    }
    { print }
    # Northwind DateOnly only formats a supplied datetime. Declare this for binlogging.
    upper ~ /^CREATE FUNCTION `DATEONLY` / { print "DETERMINISTIC NO SQL" }
' "${files[@]}" > import.sql

if [[ $sample == menagerie ]]; then
    # Prepare the two small TSVs as INSERTs so local_infile can stay disabled.
    python3 - <<'PY' >> import.sql
from pathlib import Path

for table, width in (("pet", 6), ("event", 4)):
    for line in Path(f"{table}.txt").read_bytes().splitlines():
        fields = line.split(b"\t")
        fields.extend([b"\\N"] * (width - len(fields)))
        values = ["NULL" if value == b"\\N" else f"X'{value.hex()}'" for value in fields]
        print(f"INSERT INTO `{table}` VALUES ({', '.join(values)});")
PY
    cat ins_puff_rec.sql >> import.sql
fi

"${client[@]}" --execute "CREATE DATABASE \`$schema\` CHARACTER SET utf8mb4" ||
    die "Could not create $schema on $NAME."
"${client[@]}" --abort-source-on-error "--database=$schema" < import.sql ||
    die "Import failed. The newly created $schema on $NAME may contain partial data."
rows=$("${client[@]}" --batch --skip-column-names "--database=$schema" \
    --execute "SELECT COUNT(*) FROM \`$probe\`") ||
    die "Imported $schema, but could not verify $probe."
[[ $rows =~ ^[1-9][0-9]*$ ]] || die "Imported $schema, but $probe has no rows."
printf 'Installed %s on %s (%s rows in %s).\n' "$schema" "$NAME" "$rows" "$probe"
