# Repository-local MariaDB on Oracle Linux 9

See [prerequisites and requirements](docs/requirements.md) for installation, HeatWave replication, and incremental loads. For MySQL Community 8.0, see the separate [MySQL 8.0 setup](mysql80/README.md).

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
| `./08-dump-binlog.sh [IP:PORT\|name] [FILE:POSITION]` | Exports changes from a running MariaDB instance and saves the next file and position. Use `--source-user` for TCP, `--row --tables SCHEMA.TABLE,...` for selected tables, or `--native` for MariaDB's native format. |
| `./09-load-row-binlog.sh` | Applies a row batch to MySQL or HeatWave and commits its target checkpoint with the changes. |
| `./10-install-mysqlsh.sh` | Installs the latest MySQL Shell Linux x86_64 archive under `repo/`. |
| `./11-dump-mariadb-mysqlsh.sh` | Creates a full MySQL Shell dump of a running MariaDB instance. |
| `./12-load-mysqlsh-dump.sh` | Loads a completed MySQL Shell dump into HeatWave or MySQL. |

Run the scripts in this order for a new MariaDB 10.4.13 instance. When prompted by the configuration script, name the instance `demo` and select the installed 10.4.13 version.

```bash
./01-install-mariadb.sh 10.4.13
./02-configure-mariadb.sh
./03-init-mariadb.sh etc/demo.cnf
./04-start-mariadb.sh etc/demo.cnf
./05-stop-mariadb.sh etc/demo.cnf
```

The initializer preserves initialized data and refuses a nonempty directory without MariaDB system tables. The start script passes the selected file to the server as `--defaults-file` and refuses an uninitialized data directory.

New configurations listen on all IPv4 interfaces by default. Choose the IPv4 loopback address for local TCP only, or enter the address of a specific server interface. Each instance uses a Unix socket in `run/` and an error log at `logs/<name>.err`. Startup diagnostics also go to `logs/<name>.startup.log`. When enabled, binlogs use the `mariadb-bin` prefix inside the instance's data directory. The startup script prints the socket connection command for the Linux account that initialized the database.

To run a second version, install it and create a new config with its own name, port, and data directory. An existing data directory must be compatible with the selected MariaDB version. Use a checkout path without spaces and keep it in the same location because the generated options use absolute paths.

For a MariaDB 10.4.13 test instance, select `10.4.13 (archived)` at the end of the version menu or run `./01-install-mariadb.sh 10.4.13` directly. When configuring 10.4.13, choose a fresh data directory. If the older tarball needs a library missing on Oracle Linux 9, the installer prints the missing library name before it publishes the installation.

The Git ignore rules cover `repo/`, `etc/`, `data/`, `logs/`, and `run/`.

## Remote administrator

For an existing instance, edit `bind-address` under `[mysqld]` in its `etc/*.cnf` to a server interface reachable by the intended clients, then restart it with `05-stop-mariadb.sh` and `04-start-mariadb.sh`. Keep the selected TCP port reachable only from trusted networks. The `%` host permits any client address that can reach the server. The script creates a new account and refuses to replace an existing `'myroot'@'%'` account.

```bash
./07-create-myroot.sh etc/demo.cnf
```

Set `MARIADB_HOST` to the server's hostname and use its configured port. Use your client's MariaDB executable (`mysql` in older versions) and enter the password when prompted.

```bash
/path/to/mysql --no-defaults --protocol=tcp -h "$MARIADB_HOST" -P 3306 -u myroot -p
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
| Source | MariaDB 10.4.13 | `localhost:4316` | `etc/my10_4_13.cnf` |
| Replica | MySQL 8.0.46 | `localhost:3307` | `mysql80/etc/my8046.cnf` |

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
    SOURCE_HOST = 'localhost',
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
| MariaDB 10.4.13 write source | `localhost:4316` from the relay | Application writes |
| MySQL 8.0.46 relay on Compute | `MYSQL_RELAY_HOST:3307` from HeatWave | MariaDB binlog by file and position |
| Standalone HeatWave 8.4.13 | `HEATWAVE_HOST:3306` | MySQL relay binlog by file and position |

The direct MariaDB 10.4.13 channel stopped with HeatWave SQL applier error `1782`. See the [direct replication blocker and observed channel status](docs/limitations.md#direct-replication-from-mariadb-10413-to-heatwave-8413).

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

Both export modes load directly into MySQL or HeatWave using the client installed under `mysql80/repo/`. The MySQL relay server can be offline. Use `--row` for selected InnoDB tables. The default mode reads statement-based events. [MariaDB binary log formats](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats)

For the examples below, set `MARIADB_ENDPOINT` to the source `IP:PORT` or `HOST:PORT`, `MARIADB_USER` to the source login, and `HEATWAVE_HOST` and `HEATWAVE_USER` to the target hostname and load login. The export prompts for the MariaDB password. For automation, supply it through `MARIADB_PASSWORD`. Use `--source-ssl-ca FILE` for certificate and hostname verification. The exporter uses the newest MariaDB client runtime installed under `repo/`, or the version supplied with `--source-version`. The exporter downloads retained raw binlogs over TCP and uses the captured file and position for the batch boundary. Allow local space for those temporary files. [MariaDB remote binlog options](https://mariadb.com/docs/server/clients-and-utilities/logging-tools/mariadb-binlog/mariadb-binlog-options)

A local instance name remains available for socket-based exports. TCP and socket exports have separate checkpoints. To switch an existing workflow to TCP, start from the last MariaDB position verified on the target. Reuse the same source endpoint on later exports and loads. The row loader uses that endpoint to locate the batch and only contacts the target.

See [export limitations](docs/limitations.md#incremental-binlog-export-and-load) for `MIXED` logs, supported column types, and partition DDL.

### Row-based export and load

Keep the MariaDB 10.4 source configured with `binlog_format=ROW`, `binlog_row_image=FULL`, and `binlog_checksum=CRC32`. Choose one or more InnoDB tables from the same schema, each with a primary key. The exporter records their column definitions and decodes committed inserts, updates, and deletes from those tables. It follows retained binlog rotations and skips row changes to unselected tables. DDL stops the export by default. The `--partition-ddl` option handles the supported `RANGE` operations below.

Start from a transaction boundary where the target already matches MariaDB. For a planned cutover, pause writes, confirm the managed channel has caught up, disable it, and record `SHOW MASTER STATUS` on MariaDB before resuming writes. If the relay is already offline, use the MariaDB position that corresponds to the verified target data or reconcile from a consistent snapshot. The target needs matching column definitions and primary keys, compatible collations and constraints, and no triggers on the selected tables. Avoid concurrent writes and schema changes on the target.

```bash
# Replace FILE:POSITION with the reconciled MariaDB coordinate.
./08-dump-binlog.sh --row --stream staff --tables employees.employees,employees.salaries \
  "$MARIADB_ENDPOINT" FILE:POSITION --source-user "$MARIADB_USER"
./09-load-row-binlog.sh --stream staff "$MARIADB_ENDPOINT" batch-000000001 \
  8.0.46 "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER"

# Export from the saved row checkpoint, then load the next published batch.
./08-dump-binlog.sh --row --stream staff "$MARIADB_ENDPOINT" --source-user "$MARIADB_USER"
./09-load-row-binlog.sh --stream staff "$MARIADB_ENDPOINT" batch-000000002 \
  8.0.46 "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER"
```

The named stream publishes under `logs/binlog/<source-key>/row/stream-<name>/`. For TCP, the scripts derive the source key from the endpoint. Each batch includes `schema.json`, and later exports reuse the saved table selection. The loader prompts for the target password, requires TLS, and defaults to the source schema name. Pass a final schema argument to load into another schema with matching tables. The target account needs privileges to inspect the selected tables and triggers, apply row DML, and create and update `mariadb_binlog_progress.row_streams`.

Load batches in order with `09-load-row-binlog.sh`. It checks update and delete before-images, applies the complete batch as one target transaction, and commits its HeatWave checkpoint in that same transaction. Retrying the most recently applied batch verifies its digest and returns without reapplying it. If a row differs or a batch fails, reconcile the target before retrying the same batch. Inspect the applied position with `SELECT * FROM mariadb_binlog_progress.row_streams;`.

Legacy employee-only row batches lack schema manifests. To migrate, choose a new `--stream` and re-export from the last MariaDB position reconciled with HeatWave, or start from a fresh consistent snapshot if that position is unavailable. The old checkpoint table and batches are useful for identifying the last applied position.

Verified with MariaDB 10.4.13 and an isolated schema on HeatWave 8.4.13. Testing covered two selected tables, a composite primary key, skipped row changes to an unselected table, binlog rotation, NULLs, and rollback and retries.

See [supported data types](docs/limitations.md#supported-data-types) and [tested partition operations](docs/limitations.md#partition-maintenance) for MariaDB 10.4.13 as the source.

#### Partition maintenance in a row stream

Start with an existing InnoDB table and matching single-column `RANGE` layouts on MariaDB and HeatWave. Use `--partition-ddl` on each export to split `ADD`, `REORGANIZE`, `DROP`, and `TRUNCATE PARTITION` into separate `partition.json` batches. Apply each batch in order. The destructive flag is required for `DROP` and `TRUNCATE PARTITION`.

```bash
./08-dump-binlog.sh --row --partition-ddl --stream app --tables app.logbook \
  "$MARIADB_ENDPOINT" FILE:POSITION --source-user "$MARIADB_USER"
./08-dump-binlog.sh --row --partition-ddl --stream app "$MARIADB_ENDPOINT" --source-user "$MARIADB_USER"

# Apply the first row batch before its following partition batch.
./09-load-row-binlog.sh --stream app \
  "$MARIADB_ENDPOINT" batch-000000001 8.0.46 "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER"

# This example assumes the exporter published batch 2 as partition DDL.
./09-load-row-binlog.sh --stream app --partition-ddl \
  "$MARIADB_ENDPOINT" batch-000000002 8.0.46 "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER"

# After applying batches 3 and 4, use this for a reviewed DROP or TRUNCATE in batch 5.
./09-load-row-binlog.sh --stream app --partition-ddl --allow-partition-data-loss \
  "$MARIADB_ENDPOINT" batch-000000005 8.0.46 "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER"
```

Use the batch numbers and artifact names printed by the exporter. A partition batch has `batch-kind` set to `partition`, an empty `dump.sql`, and the reviewed operation in `partition.json`. Apply it through `09-load-row-binlog.sh` using an account that can run the selected `ALTER TABLE` and write the checkpoint and pending-operation tables. [Partition scope and recovery](docs/limitations.md#partition-maintenance)

The exporter can publish later batches while HeatWave is still waiting for a partition change. Use `mariadb_binlog_progress.row_streams` to check the last applied batch and `mariadb_binlog_progress.partition_pending` to inspect an incomplete partition batch. If the loader disconnects, retry the same batch so it can distinguish a completed ALTER from one that still needs to run. Keep other writes and DDL off the target table during this process.

### Statement-based export and load

Changing the source format to `STATEMENT` affects future events only. Use the row workflow above for matching row events already recorded in the MariaDB binlog.

For a planned switch, pause application writes and let the native channel catch up before disabling it. If it is already behind, reconcile the target to a consistent source snapshot before starting the statement stream. Enable binary logging and set `binlog_format=STATEMENT` under `[mysqld]` in the chosen `etc/*.cnf`, then restart the source so every writer picks up the setting. Record the MariaDB file and position that matches the target data before resuming writes. Use a transaction boundary from `SHOW MASTER STATUS` or from the consistent snapshot used to seed the target.

```bash
./08-dump-binlog.sh "$MARIADB_ENDPOINT" FILE:POSITION --source-user "$MARIADB_USER"
./08-dump-binlog.sh "$MARIADB_ENDPOINT" --source-user "$MARIADB_USER"
```

The first run takes a file and byte position. Subsequent runs start from the saved position and follow rotations across retained files. Each completed batch has `dump.sql` and a `checkpoint` containing the next `FILE:POSITION`, both published together under `logs/binlog/<name>/mysql/batch-*/`. A failed dump leaves the previous checkpoint in place. A run with no new events creates no batch.

Apply completed batches in number order using an account with the privileges required by the SQL in the dump. Set `BINLOG_DUMP` to the `dump.sql` path printed by the exporter. This example connects directly to the HeatWave endpoint over TLS using the MySQL client installed by `mysql80/`.

```bash
./mysql80/repo/mysql-8.0.46/bin/mysql --no-defaults --binary-mode --skip-reconnect \
  --protocol=tcp -h "$HEATWAVE_HOST" -P 3306 -u "$HEATWAVE_USER" -p --ssl-mode=REQUIRED \
  < "$BINLOG_DUMP"
```

Record the last successfully imported batch separately from the export checkpoint. If the client fails or disconnects, reconcile the target against that batch before retrying. Earlier transactions in the same batch may already have committed. Before resuming native replication later, reconcile the relay and HeatWave and set the channel to the relay position that matches HeatWave's data to avoid applying the same changes twice.

The SQL replay workflow requires compatible statements, schemas, and collations. Use it for persistent tables and avoid workloads that depend on temporary tables or session state across batches. MySQL export rejects row events and binlog entries that require `LOAD DATA` side files. `--native` keeps MariaDB's replay format for a MariaDB target and stores a separate checkpoint under `logs/binlog/<name>/native/`.

The revised export was verified from MariaDB 10.4.13 into a scratch MySQL 8.0.46 instance and an isolated schema on HeatWave 8.4.13. Two batches reproduced inserts, an update, and a delete across a binlog rotation. A repeat export with no new events left the checkpoint unchanged. A separate row-event test rejected the batch and preserved the prior checkpoint.

## Full MariaDB dump and load with MySQL Shell

Install MySQL Shell on a host that can reach MariaDB for the export and on a host that can reach the target for the load. The installer selects the latest Linux x86_64 generic archive published in Oracle's catalog, verifies its published checksum, and installs it under `repo/mysql-shell-<version>/`. Use `--list` to show the available latest release. The dump and load scripts use the newest installed copy by default. Use `--mysqlsh-version VERSION` to select another installed package. [Oracle MySQL Shell downloads](https://dev.mysql.com/downloads/shell/?os=2)

```bash
./10-install-mysqlsh.sh
./11-dump-mariadb-mysqlsh.sh "$MARIADB_ENDPOINT" baseline --source-user "$MARIADB_USER" \
  --heatwave --strip-definers \
  --target-version 8.4.13

# Set FULL_DUMP to the completed directory printed by the export command.
./12-load-mysqlsh-dump.sh "$FULL_DUMP" "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER" \
  --heatwave --dry-run
./12-load-mysqlsh-dump.sh "$FULL_DUMP" "$HEATWAVE_HOST" 3306 "$HEATWAVE_USER" \
  --heatwave
```

The TCP export accepts the same source password and TLS options as the incremental exporter. It requires a MariaDB client runtime only when exporting grants with `--include-user`. To dump a local instance over its Unix socket, pass the instance name instead of the endpoint and omit `--source-user`. A full dump includes application schemas and views and excludes system schemas. Repeat `--include-schema NAME` to select individual application schemas. Events, triggers, and routines are included by default. Use `--skip-events`, `--skip-triggers`, or `--skip-routines` to exclude them. Review event schedules and status before loading events on a target with the event scheduler enabled. Pause schema changes while dumping and quiesce writes to any nontransactional tables if a consistent snapshot is required. Keep the completed directory intact, including `@.json`, `@.done.json`, and the table and object files. [MySQL Shell dump utility](https://dev.mysql.com/doc/mysql-shell/26.10/en/mysql-shell-utilities-dump-instance-schema.html)

`--heatwave` enables MySQL Shell's compatibility checks. `--strip-definers` removes explicit definers and changes views and routines to `SQL SECURITY INVOKER`. Check that callers have the privileges they need under the new security mode. Use `--compatibility NAME` to pass other MySQL Shell compatibility options, such as `strip_restricted_grants` or `create_invisible_pks`. The exporter removes MariaDB's legacy `NO_AUTO_CREATE_USER` from the stored-object SQL mode prologue so MySQL 8 can load the tested objects. [Oracle HeatWave export compatibility](https://docs.oracle.com/en-us/iaas/mysql-database/doc/exporting-mysql-instance.html)

For a regular MySQL target, omit `--heatwave` and set `--target-version` on the dump to the target's version. The load prompts for the target password and requires TLS. Use `--ssl-ca FILE` to also verify the server certificate and hostname, or `--passwords-from-stdin` with a secret provider. The target must allow `local_infile` for MySQL Shell's data load. Use a destination without conflicting objects. For a retry, use the same dump and keep its load progress file. Use `--progress-file FILE` to choose a separate progress file when loading into another target. [MySQL Shell dump loading utility](https://docs.oracle.com/cd/E17952_01/mysql-shell-8.4-en/mysql-shell-utilities-load-dump.html)

### Application accounts

MySQL Shell rejects `users:true` against MariaDB. To include accounts, repeat `--include-user USER@HOST` during dump and pass `--users` during load. The dump saves selected application accounts and supported schema and table grants in `mariadb-accounts.json`. The loader checks for account name collisions, loads the schemas, then creates the accounts **locked** with new random credentials. Set each password and unlock the account on the target when ready. System accounts, source password hashes, roles, global privileges, and unsupported grant types are outside this migration path. If account creation or a grant fails partway through, reconcile the partially created accounts before retrying that step. The existing data load progress remains available.

See [full dump prerequisites](docs/requirements.md#full-dump-and-load-with-mysql-shell) and [compatibility limits](docs/limitations.md#full-dump-with-mysql-shell) before migrating.

[MariaDB binary tarball installation](https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/installing-mariadb-binary-tarballs)
