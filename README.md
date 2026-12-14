# Repository-local MariaDB on Oracle Linux 9

For MySQL Community 8.0, see the separate [MySQL 8.0 setup](mysql80/README.md).

These scripts use the MariaDB Community Server Linux **x86_64** binary tarballs. Install the prerequisites once on Oracle Linux 9, then run the numbered scripts as the same regular Linux account.

```bash
sudo dnf install -y curl python3 tar gzip util-linux gnutls libaio libxcrypt-compat
```

| Script | What it does |
| --- | --- |
| `./01-install-mariadb.sh --list` | Lists Linux x86_64 tarballs from the live MariaDB catalog for stable release series, plus archived 10.4.13. |
| `./01-install-mariadb.sh` | Shows the numbered version menu, verifies the download against MariaDB's published SHA-256 checksum, and installs to `repo/mariadb-<version>/`. You can also pass an exact archive version, for example `./01-install-mariadb.sh 11.4.14`. |
| `./02-configure-mariadb.sh` | Asks for an instance name, installed version, data subdirectory, TCP port, bind IPv4 address, and whether to enable the binary log. It writes the instance's option file to `etc/<name>.cnf` and refuses duplicate names, data directories, or ports. |
| `./03-init-mariadb.sh [name]` | Initializes the database files using the selected configuration's `basedir` and `datadir`. Omit the name for a numbered configuration menu. |
| `./04-start-mariadb.sh [name]` | Starts the selected instance in the background with its configuration file. The data directory must already be initialized. Omit the name for a numbered instance menu. |
| `./05-stop-mariadb.sh [name]` | Gracefully stops the selected instance. Omit the name for a numbered instance menu. |
| `./06-install-sample-db.sh [name] [sample]` | Optionally downloads and imports a sample while the instance is running. Omit the sample for a numbered menu or use `--list` to see the supported names. |
| `./07-create-myroot.sh [name]` | Creates the password-authenticated administrator `'myroot'@'%'` on a running instance. It prompts for a password and uses the instance owner's Unix socket login. |

Run the scripts in this order for a new MariaDB 10.4.13 instance. When prompted by the configuration script, name the instance `demo` and select the installed 10.4.13 version.

```bash
./01-install-mariadb.sh 10.4.13
./02-configure-mariadb.sh
./03-init-mariadb.sh etc/demo.cnf
./04-start-mariadb.sh etc/demo.cnf
./05-stop-mariadb.sh etc/demo.cnf
```

The initializer preserves initialized data and refuses a nonempty directory without MariaDB system tables. The start script passes the selected file to the server as `--defaults-file` and refuses an uninitialized data directory.

New configurations default to `0.0.0.0` for TCP. Choose `127.0.0.1` for local TCP only or enter a specific server IPv4 address. Each instance uses a Unix socket in `run/` and an error log at `logs/<name>.err`. Startup diagnostics also go to `logs/<name>.startup.log`. When enabled, binlogs use the `mariadb-bin` prefix inside the instance's data directory. The startup script prints the socket connection command for the Linux account that initialized the database.

To run a second version, install it and create a new config with its own name, port, and data directory. An existing data directory must be compatible with the selected MariaDB version. Use a checkout path without spaces and keep it in the same location because the generated options use absolute paths.

For a MariaDB 10.4.13 test instance, select `10.4.13 (archived)` at the end of the version menu or run `./01-install-mariadb.sh 10.4.13` directly. When configuring 10.4.13, choose a fresh data directory. If the older tarball needs a library missing on Oracle Linux 9, the installer prints the missing library name before it publishes the installation.

The Git ignore rules cover `repo/`, `etc/`, `data/`, `logs/`, and `run/`.

## Remote administrator

For an existing instance, edit `bind-address` under `[mysqld]` in its `etc/*.cnf` to `0.0.0.0` and restart it with `05-stop-mariadb.sh` and `04-start-mariadb.sh`. Keep the selected TCP port reachable only from trusted networks. The `%` host permits any client address that can reach the server. The script creates a new account and refuses to replace an existing `'myroot'@'%'` account.

```bash
./07-create-myroot.sh etc/demo.cnf
```

From a client, connect to the server's actual address and port. Use your client's MariaDB executable (`mysql` in older versions) and enter the password when prompted.

```bash
/path/to/mysql --no-defaults --protocol=tcp -h 10.0.0.10 -P 3306 -u myroot -p
```

## Sample databases

```bash
./06-install-sample-db.sh --list
./06-install-sample-db.sh demo sakila
```

The importer uses the SQL client under the instance's configured `basedir` (`bin/mariadb` or legacy `bin/mysql`), the instance's Unix socket, and the Linux account that initialized it. It verifies the download against a pinned SHA-256 checksum and refuses to import over an existing database. Employees and Test_DB are the same sample. The [Dataedo catalog](https://dataedo.com/kb/databases/mariadb/sample-databases) also lists SportDB, whose original MySQL download is unavailable.

In `world_x`, MariaDB fills the `countryinfo._id` primary key from the JSON document on insert. If you later edit the document's `_id`, update the primary key separately.

[MariaDB binary tarball installation](https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/installing-mariadb/binary-packages/installing-mariadb-binary-tarballs)
