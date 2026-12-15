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

## HeatWave 8.4.13 inbound replication

MariaDB 10.4.13 remains the write source. MySQL Community 8.0.46 on the same Compute instance receives the MariaDB changes and writes them to its own binlog. HeatWave reads that MySQL binlog through its managed inbound channel, `replication_channel`. Oracle lists MySQL on Compute as a supported inbound source for HeatWave. [Supported inbound replication scenarios](https://docs.oracle.com/en-us/iaas/mysql-database/doc/supported-inbound-replication-scenarios.html)

| Role | Endpoint in this deployment | Upstream |
| --- | --- | --- |
| MariaDB 10.4.13 write source | `127.0.0.1:4316` from the relay | Application writes |
| MySQL 8.0.46 relay on Compute | `10.21.149.243:3307` from HeatWave | MariaDB binlog by file and position |
| Standalone HeatWave 8.4.13 | `10.21.149.28:3306` | MySQL relay binlog by file and position |

### Why the direct MariaDB channel stopped

The direct channel reached MariaDB and read through `mariadb-bin.000002:4606`. The receiver stayed running, but the SQL applier stopped at `mariadb-bin.000002:4408`. OCI reported `NEEDS_ATTENTION` and the applier reported error `1782`.

```text
@@SESSION.GTID_NEXT cannot be set to ANONYMOUS when @@GLOBAL.GTID_MODE = ON
```

HeatWave already had `GTID_MODE=ON`, and the channel already used `ASSIGN_GTIDS_TO_ANONYMOUS_TRANSACTIONS=LOCAL`. The failing MariaDB row transaction lacked the explicit MySQL `Anonymous_GTID` event that the applier uses to assign a GTID. The transaction also contained no `Annotate_rows` event. Disabling `binlog_annotate_row_events` addressed the earlier `13121` error on the MariaDB-to-MySQL hop. Error `1782` persisted on the direct HeatWave channel with annotations disabled. MySQL documents a similar `1782` failure with older MySQL binlogs that lack the anonymous transaction marker. [MySQL bug #102756](https://bugs.mysql.com/bug.php?id=102756)

### Relay and channel settings

Keep the [MariaDB-to-MySQL settings above](#mariadb-to-mysql-row-replication). The MySQL relay uses `gtid_mode=ON_PERMISSIVE` to accept the incoming anonymous transactions, `binlog_format=ROW`, and `log_replica_updates=ON` to publish those transactions to its own binlog. The relay emitted MySQL `Anonymous_GTID` events for the affected row transactions. HeatWave could then assign GTIDs while retaining `GTID_MODE=ON`. [MySQL GTID modes](https://dev.mysql.com/doc/refman/8.0/en/replication-mode-change-online-concepts.html) · [Oracle source configuration](https://docs.oracle.com/en-us/iaas/mysql-database/doc/source-configuration.html)

On the existing OCI channel, set the source to the relay's private endpoint and set TLS mode to `REQUIRED`. The relay uses a dedicated account, `heatwave_repl`, scoped to the HeatWave private IP with `REPLICATION SLAVE` and `REPLICATION CLIENT`. The Compute host firewall allows this endpoint to reach TCP `3307`. Use a verified **MySQL relay** binlog file and offset and select **Same UUID as target DB system** (`ASSIGN_TARGET_UUID`). Oracle offers this file-and-position option for standalone DB systems. [Creating a replication channel](https://docs.oracle.com/en-us/iaas/mysql-database/doc/creating-replication-channel.html)

Run the OCI CLI on a Compute instance whose principal has IAM permission to read and update the channel. The repair used `oci mysql channel update-from-mysql` with `--auth instance_principal` to disable the channel, repoint it, and re-enable it. Check the managed channel state from that instance. [OCI instance principals](https://docs.oracle.com/en-us/iaas/Content/Identity/Tasks/callingservicesfrominstances.htm) · [OCI channel update command](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/mysql/channel/update-from-mysql.html)

```bash
oci mysql channel get --auth instance_principal --region uk-london-1 \
  --channel-id "$HEATWAVE_CHANNEL_OCID" \
  --query 'data.{state:"lifecycle-state",source:source.hostname,port:source.port}'
```

### Cutover and verification

On 14 December 2026, the comparison found six missing rows in `employees.employees`. After disabling the direct channel, the repair backfilled `199991` and `199992` and started the relay-backed channel at `mysql-bin.000005:3245`. HeatWave replayed `199993` through `199996` and caught up at `mysql-bin.000005:4569`. All six rows matched the relay. For a future cutover, compare the target with the relay and use a retained transaction boundary that matches the reconciled data. The offsets above record this repair.

Run `SHOW REPLICA STATUS\G` on the relay and the following on HeatWave.

```sql
SHOW REPLICA STATUS FOR CHANNEL 'replication_channel'\G
```

The repair finished with the OCI channel `ACTIVE`. Both hops reported running receiver and applier threads, zero I/O and SQL errors, and zero seconds of replication lag. On HeatWave, `Source_Host` and `Source_Port` identified the MySQL relay, and the executed file and position matched the relay binlog.

A new insert on MariaDB after the cutover confirmed both hops. Employee `199997` matched on MariaDB, the MySQL relay, and HeatWave. The relay reached MariaDB offset `4804`, and HeatWave reached `mysql-bin.000005:4900`. Both hops still reported zero errors and zero seconds of lag.

## Incremental binlog SQL for MySQL

Both export modes load directly into MySQL or HeatWave using the client installed under `mysql80/repo/`. The MySQL relay server can be offline. Use `--row` for the `employees.employees` row workflow below. The default mode reads statement-based events. [MariaDB binary log formats](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats)

### Row-based export and load for `employees.employees`

Keep the MariaDB 10.4 source configured with `binlog_format=ROW`, `binlog_row_image=FULL`, and `binlog_checksum=CRC32`. The row mode decodes the repository's original `employees.employees` table, including its signed integer primary key, dates, `utf8mb4` names, and `gender` enum. It supports committed inserts, updates, and deletes on that table and follows retained binlog rotations. It stops before publishing a batch containing DDL, statement events, changes to another table, or unsupported row metadata. Use the statement workflow or native replication when you need to copy a wider workload.

Start from a transaction boundary where the target already matches MariaDB. For a planned cutover, pause writes, confirm the managed channel has caught up, disable it, and record `SHOW MASTER STATUS` on MariaDB before resuming writes. If the relay is already offline, use the MariaDB position that corresponds to the verified target data or reconcile from a consistent snapshot. Keep the source and target foreign-key behavior aligned and avoid concurrent schema changes or writes to the target table during replay. The target table must use the sample's InnoDB definition and have no triggers.

```bash
# Replace FILE:POSITION with the reconciled MariaDB coordinate.
./08-dump-binlog.sh --row my10_4_13 FILE:POSITION
./09-load-row-binlog.sh my10_4_13 batch-000000001 8.0.46 10.21.149.28 3306 admin

# Export from the saved row checkpoint, then load the next published batch.
./08-dump-binlog.sh --row my10_4_13
./09-load-row-binlog.sh my10_4_13 batch-000000002 8.0.46 10.21.149.28 3306 admin
```

`--row` publishes under `logs/binlog/<instance>/row/`, with its own export checkpoint. The loader prompts for the target password and requires TLS. It uses `employees` as the target schema by default. Pass a final schema argument to load into another schema with the same table definition. Use an account that can inspect the table and its triggers, apply row DML, and create and update `mariadb_binlog_progress.employee_row_streams`.

Load batches in order with `09-load-row-binlog.sh`. It checks update and delete before-images, applies the complete batch as one target transaction, and commits its HeatWave checkpoint in that same transaction. Retrying the most recently applied batch verifies its digest and returns without reapplying it. If a row differs or a batch fails, inspect and reconcile the target before retrying the same batch. Inspect the applied position with `SELECT * FROM mariadb_binlog_progress.employee_row_streams;`.

Verified with MariaDB 10.4.13 and an isolated schema on HeatWave 8.4.13. The test covered binlog rotation, multibyte and binary-safe values, a primary-key update, a delete, duplicate and out-of-order loads, and rollback on a mismatched target row.

### Statement-based export and load

Changing the source format to `STATEMENT` affects future events only. Use the row workflow above for matching row events already recorded in the MariaDB binlog.

For a planned switch, pause application writes and let the native channel catch up before disabling it. If it is already behind, reconcile the target to a consistent source snapshot before starting the statement stream. Enable binary logging and set `binlog_format=STATEMENT` under `[mysqld]` in the chosen `etc/*.cnf`, then restart the source so every writer picks up the setting. Record the MariaDB file and position that matches the target data before resuming writes. Use a transaction boundary from `SHOW MASTER STATUS` or from the consistent snapshot used to seed the target.

```bash
./08-dump-binlog.sh etc/demo.cnf mariadb-bin.000001:4
./08-dump-binlog.sh etc/demo.cnf
```

The first run takes a file and byte position. Subsequent runs start from the saved position and follow rotations across retained files. Each completed batch has `dump.sql` and a `checkpoint` containing the next `FILE:POSITION`, both published together under `logs/binlog/<name>/mysql/batch-*/`. A failed dump leaves the previous checkpoint in place. A run with no new events creates no batch.

Apply completed batches in number order using an account with the privileges required by the SQL in the dump. This example connects directly to the HeatWave endpoint over TLS using the MySQL client installed by `mysql80/`.

```bash
./mysql80/repo/mysql-8.0.46/bin/mysql --no-defaults --binary-mode --skip-reconnect \
  --protocol=tcp -h 10.21.149.28 -P 3306 -u admin -p --ssl-mode=REQUIRED \
  < logs/binlog/demo/mysql/batch-000000001/dump.sql
```

Record the last successfully imported batch separately from the export checkpoint. If the client fails or disconnects, reconcile the target against that batch before retrying. Earlier transactions in the same batch may already have committed. Before resuming native replication later, reconcile the relay and HeatWave and set the channel to the relay position that matches HeatWave's data to avoid applying the same changes twice.

The SQL replay workflow requires compatible statements, schemas, and collations. Use it for persistent tables and avoid workloads that depend on temporary tables or session state across batches. MySQL export rejects row events and binlog entries that require `LOAD DATA` side files. `--native` keeps MariaDB's replay format for a MariaDB target and stores a separate checkpoint under `logs/binlog/<name>/native/`.

The revised export was verified from MariaDB 10.4.13 into a scratch MySQL 8.0.46 instance and an isolated schema on HeatWave 8.4.13. Two batches reproduced inserts, an update, and a delete across a binlog rotation. A repeat export with no new events left the checkpoint unchanged. A separate row-event test rejected the batch and preserved the prior checkpoint.

[MariaDB binary tarball installation](https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/installing-mariadb/binary-packages/installing-mariadb-binary-tarballs)
