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
| `./08-dump-binlog.sh [name] [FILE:POSITION]` | Exports changes from a running MariaDB instance and saves the next binary log file and position. The default output is statement SQL for MySQL. Use `--native` before the instance name for MariaDB's native format. |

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

## MariaDB to MySQL row replication

The verified setup uses a native MySQL replica channel between two instances on the same Oracle Linux host.

| Role | Version | Local TCP endpoint | Configuration |
| --- | --- | --- | --- |
| Source | MariaDB 10.4.13 | `127.0.0.1:4316` | `etc/my10_4_13.cnf` |
| Replica | MySQL 8.0.46 | `127.0.0.1:3307` | `mysql80/etc/my8046.cnf` |

The replica follows the MariaDB binary log by file and position. Both instances must have different `server-id` values. Keep row logging on the MariaDB source and disable its optional SQL annotations. On MySQL, `ON_PERMISSIVE` lets the replica apply incoming anonymous transactions while continuing to assign GTIDs to its own transactions. [MariaDB binary log formats](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats) · [MySQL GTID modes](https://dev.mysql.com/doc/refman/8.0/en/replication-mode-change-online-concepts.html)

Set these options under `[mysqld]` in the MariaDB source config `etc/my10_4_13.cnf`.

```ini
[mysqld]
port=4316
server-id=4316
log_bin=/home/opc/mariadb2hw/data/my10_4_13/mariadb-bin
binlog_format=ROW
binlog_annotate_row_events=OFF
```

Set these options under `[mysqld]` in the MySQL replica config `mysql80/etc/my8046.cnf`.

```ini
[mysqld]
port=3307
server-id=2
gtid_mode=ON_PERMISSIVE
enforce_gtid_consistency=ON
```

For a running MariaDB server, `SET GLOBAL binlog_annotate_row_events = OFF;` sets the default for new connections immediately. The config file preserves the setting across server restarts. Writers that connected before the global change need to reconnect or run the following once in each existing session.

```sql
SET SESSION binlog_annotate_row_events = OFF;
```

### Configure or recover the channel

For a new replica, load a consistent copy of the source data and retain the binary log file and position recorded with that copy. For recovery, use the replica's last successfully applied transaction boundary after reconciling any changes already applied by hand. A coordinate taken from the current source status alone does not establish that the replica contains the preceding changes. [MySQL snapshot and replication coordinates](https://dev.mysql.com/doc/refman/8.0/en/replication-howto-masterstatus.html)

On MySQL port `3307`, stop an existing channel before changing its configuration. The example uses the channel's stored source credentials. For a new channel, also supply its replication user and password. Replace the file and position placeholders with the verified resume coordinate. [MySQL channel configuration](https://dev.mysql.com/doc/refman/8.0/en/change-replication-source-to.html)

```sql
STOP REPLICA;

CHANGE REPLICATION SOURCE TO
    SOURCE_HOST = '127.0.0.1',
    SOURCE_PORT = 4316,
    SOURCE_AUTO_POSITION = 0,
    ASSIGN_GTIDS_TO_ANONYMOUS_TRANSACTIONS = OFF,
    SOURCE_LOG_FILE = '<verified_file>',
    SOURCE_LOG_POS = <verified_position>;

START REPLICA;
```

If the running MySQL server still reports `GTID_MODE=ON`, apply `SET GLOBAL gtid_mode = 'ON_PERMISSIVE';` after turning off GTID assignment and before restarting the channel. This server-wide change assumes the MySQL instance has no other channels or downstream replicas that depend on a stricter GTID mode. Save the same value in the config for future restarts. [MySQL online GTID mode changes](https://dev.mysql.com/doc/refman/8.0/en/replication-mode-change-online-concepts.html)

### Verify and troubleshoot

On MariaDB, check the annotation settings for the connection that will perform writes and get the source coordinate.

```sql
SELECT @@GLOBAL.binlog_annotate_row_events AS global_default,
       @@SESSION.binlog_annotate_row_events AS current_session;
SHOW MASTER STATUS;
```

On MySQL, check the receiver and applier and read back the replicated row.

```sql
SHOW REPLICA STATUS\G

SELECT emp_no, birth_date, first_name, last_name, gender, hire_date
FROM employees.employees
WHERE emp_no = 199994;
```

Both `Replica_IO_Running` and `Replica_SQL_Running` should report `Yes`. Check that `Last_IO_Errno` and `Last_SQL_Errno` are `0` and compare the replica's `Relay_Source_Log_File` and `Exec_Source_Log_Pos` with the source's file and position. `Seconds_Behind_Source` should be `0` when caught up. [MySQL replica status fields](https://dev.mysql.com/doc/refman/8.0/en/show-replica-status.html)

During the repair on 14 December 2026, MySQL stopped at `mariadb-bin.000002:1601` with error `13121` while reading a relay log containing MariaDB's `Annotate_rows` event. The pending insert for employee `199992` was verified against the source and applied before the channel resumed at `mariadb-bin.000002:1910`. Error `1782` during the subsequent test identified MySQL's strict GTID mode as a second blocker. After the compatibility settings were applied, an insert, update, and delete all replicated on a fresh connection. The later inserts for employees `199993` and `199994` also matched on both servers. At the last check, replication had zero lag and errors, with both servers at `mariadb-bin.000002:4210`.

## Incremental binlog SQL for MySQL

This is a separate export workflow for statement-based logs. Use the row-replication configuration above for the verified native channel.

Enable binary logging on the MariaDB instance and set `binlog_format=STATEMENT` under `[mysqld]` in the selected `etc/*.cnf`. For an existing instance, restart it and choose the first coordinate you intend to copy from `SHOW MASTER STATUS` or a coordinate recorded with your initial backup. The target needs compatible schemas and the data state corresponding to that coordinate. Choose a transaction boundary for the initial position.

```bash
./08-dump-binlog.sh etc/demo.cnf mariadb-bin.000001:4
./08-dump-binlog.sh etc/demo.cnf
```

The first run takes a file and byte position. Subsequent runs start from the saved position and follow rotations across retained files. Each completed batch has `dump.sql` and a `checkpoint` containing the next `FILE:POSITION`, both published together under `logs/binlog/<name>/mysql/batch-*/`. A failed dump leaves the previous checkpoint in place.

Apply completed SQL batches to MySQL in batch-number order. For example, with a MySQL target on port `3307` and the MySQL client installed by `mysql80/`:

```bash
./mysql80/repo/mysql-8.0.46/bin/mysql --no-defaults --protocol=tcp \
  -h 127.0.0.1 -P 3307 -u myroot -p \
  < logs/binlog/demo/mysql/batch-000000001/dump.sql
```

The checkpoint records export progress. If an import fails, keep the dump and resolve the MySQL error before applying later batches. MySQL mode rejects row events and binary log entries that require `LOAD DATA` side files. Source SQL, collations, and schema definitions still need to work on the target MySQL server. `--native` keeps MariaDB's original replay format and stores a separate checkpoint under `logs/binlog/<name>/native/`.

[MariaDB binary tarball installation](https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/installing-mariadb/binary-packages/installing-mariadb-binary-tarballs)
