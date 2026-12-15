# MariaDB to HeatWave replication and export limitations

## Direct replication from MariaDB 10.4.13 to HeatWave 8.4.13

The blocker in the tested direct channel was **GTID handling in the HeatWave SQL applier**. HeatWave connected to MariaDB and received its binlog. It could not apply a row transaction that lacked the MySQL `Anonymous_GTID` event used by the channel's GTID assignment policy.

| What we checked | Result |
| --- | --- |
| OCI channel state | `NEEDS_ATTENTION` |
| Receiver | Running, read through `mariadb-bin.000002:4606` |
| SQL applier | Stopped, last executed position `mariadb-bin.000002:4408` |
| HeatWave GTID mode | `ON` |
| Channel GTID assignment | `LOCAL` (`ASSIGN_TARGET_UUID` in OCI) |
| SQL error | `1782` |

```text
@@SESSION.GTID_NEXT cannot be set to ANONYMOUS when @@GLOBAL.GTID_MODE = ON
```

The failing MariaDB transaction had no MySQL `Anonymous_GTID` marker and no `Annotate_rows` event. Turning off `binlog_annotate_row_events` resolved an earlier `13121` error on the MariaDB-to-MySQL hop. The direct HeatWave channel still failed with `1782` after that setting was off. MySQL bug #102756 documents a similar failure with an older MySQL binlog that lacks the anonymous transaction marker. MariaDB and MySQL implement incompatible GTID formats, so enabling MariaDB GTIDs does not provide MySQL GTID auto-positioning. [MySQL bug #102756](https://bugs.mysql.com/bug.php?id=102756) · [MariaDB GTID documentation](https://mariadb.com/docs/server/ha-and-performance/standard-replication/gtid)

The verified path uses a MySQL Community 8.0.46 relay on Compute. It receives the MariaDB stream by file and position in `ON_PERMISSIVE` mode and writes the applied changes to its own binlog with `log_replica_updates=ON`. For the transactions in this test, that binlog contained explicit MySQL `Anonymous_GTID` events. The standalone HeatWave channel could then assign GTIDs and apply the transactions with `GTID_MODE=ON`. Oracle lists MySQL on Compute as a supported inbound source. See the [relay and channel settings](../README.md#relay-and-channel-settings) for the tested configuration. [Oracle supported inbound sources](https://docs.oracle.com/en-us/iaas/mysql-database/doc/supported-inbound-replication-scenarios.html) · [Oracle channel positioning options](https://docs.oracle.com/en-us/iaas/mysql-database/doc/creating-replication-channel.html)

## Incremental binlog export and load

The [dump-and-load workflows](../README.md#incremental-binlog-sql-for-mysql) can connect directly to HeatWave with the relay offline. Start at a source transaction boundary that matches the target data.

For a TCP source, the exporter retrieves each required retained binlog as a temporary raw file, even when the requested range begins or ends inside that file. It publishes only the range through the captured source checkpoint and removes the temporary copies. A remote checkpoint is tied to its endpoint and to a fingerprint of the binlog through the saved byte position. If required source logs are purged or the recorded file is replaced, resume from a reconciled baseline.

### Mixed logging

With `binlog_format=MIXED`, MariaDB can log statement events and row events in the same transaction. The default exporter rejects row events, and `--row` rejects statement events. Switching modes between batches cannot replay a mixed transaction. Use the relay for that range, or reconcile HeatWave from a consistent snapshot and start a fresh row export at the matching MariaDB position. Changing the source format affects future events only. [MariaDB mixed logging](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats#mixed-logging)

### Row mode and supported objects

Each row stream selects one or more InnoDB tables from a single MariaDB 10.4 schema. Each table must have a primary key, which may be composite. The exporter captures a schema manifest and checks the row event's type and shape against it. This supplies information such as signedness and column names that MariaDB 10.4 does not put in its binlog's optional row metadata. MariaDB 10.5 introduced `binlog_row_metadata`. The current decoder requires full row images and CRC32. [MariaDB replication variables](https://mariadb.com/docs/server/ha-and-performance/standard-replication/replication-and-binary-log-system-variables#binlog_row_metadata)

#### Supported data types

| Family | Types accepted by `--row` | Requirements |
| --- | --- | --- |
| Integers | `TINYINT`, `SMALLINT`, `MEDIUMINT`, `INT`, `BIGINT` | Match source and target signedness. |
| Exact decimal | `DECIMAL` | Match precision and scale. |
| Floating point | `FLOAT`, `DOUBLE` | Use finite values. |
| Bit | `BIT` | Match bit width. |
| Date and time | `DATE`, `YEAR`, `DATETIME`, `TIMESTAMP`, `TIME` | Use the packed temporal formats and matching fractional precision where applicable. The loader uses UTC for `TIMESTAMP`. Values must fit MySQL's supported ranges. |
| Character | `CHAR`, `VARCHAR`, `TINYTEXT`, `TEXT`, `MEDIUMTEXT`, `LONGTEXT` | Match column length and character set. Fixed `CHAR` supports `utf8mb4`, `utf8mb3`, `latin1`, and `ascii`. |
| Binary | `BINARY`, `VARBINARY`, `TINYBLOB`, `BLOB`, `MEDIUMBLOB`, `LONGBLOB` | Match the column size or blob family. |
| Enumerated values | `ENUM`, `SET` | Match the declared values and their order. Invalid `ENUM` ordinal zero stops export. |

Nullable columns are supported. Tests on HeatWave 8.4.13 exercised signed `TINYINT`, `SMALLINT`, `INT`, and `BIGINT`, unsigned `MEDIUMINT` and `BIGINT`, and representative values from the other families in the table. The test also covered fractional times, multibyte text, binary data, NULLs, and a composite primary key.

Native MySQL `JSON`, spatial types, generated columns, legacy temporal encodings, and zero dates are outside this mapping. MariaDB stores `JSON` as text. A MariaDB `JSON` column can be copied to a matching text column while retaining its text representation. [MariaDB JSON storage](https://mariadb.com/docs/server/reference/data-types/string-data-types/json) · [MySQL TIME range](https://dev.mysql.com/doc/refman/8.4/en/time.html)

Row changes to unselected tables are skipped. Include any cascading parent of a selected table and use equivalent foreign-key behavior on both sides. Views, routines, statement events, and target triggers are outside the row workflow. Schema changes and unsupported events stop export without publishing a batch. The loader compares target columns and keys with the manifest, checks update and delete before-images, and commits row batches and their target checkpoints together.

### Partition maintenance

| Operation | Validation result |
| --- | --- |
| `INSERT`, `UPDATE`, `DELETE` on a pre-created `RANGE(emp_no)` table | Replayed into HeatWave 8.4.13 using the sample column layout and matching partition definitions. The test included a primary-key update that moved a row between partitions. |
| `CREATE TABLE ... PARTITION BY RANGE` | Create the table separately before starting the row stream. |
| `ADD PARTITION`, `REORGANIZE PARTITION` | Supported with `--partition-ddl` on existing single-column `RANGE` tables. Bounds must be integers or `MAXVALUE`. Reorganization requires contiguous partitions and the same upper boundary. |
| `DROP PARTITION`, `TRUNCATE PARTITION` | Supported on the same layouts. The loader requires `--allow-partition-data-loss` and verifies total and affected-partition row counts. |

MariaDB logs partition DDL as statements even with `binlog_format=ROW`. The opt-in exporter publishes each supported ALTER separately from the surrounding row changes. The loader runs that ALTER and advances the checkpoint only after verifying the resulting definitions and counts. `DROP PARTITION` and `TRUNCATE PARTITION` remove rows through DDL. The binlog contains no individual delete events for those rows. [MariaDB binary log formats](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats) · [MySQL RANGE partition management](https://dev.mysql.com/doc/refman/8.4/en/partitioning-management-range-list.html)

The partition test used an isolated table without foreign keys. In the live sample, `dept_emp`, `dept_manager`, `salaries`, and `titles` reference `employees`. MySQL 8.4 prevents partitioning InnoDB tables referenced by foreign keys. [MySQL partitioning restrictions](https://dev.mysql.com/doc/refman/8.4/en/partitioning-limitations.html)

#### Partition checkpoints and recovery

MySQL `ALTER TABLE` implicitly commits, so the DDL and checkpoint use separate commits. The loader records a pending operation before the ALTER and records completion after verification. [MySQL atomic DDL](https://dev.mysql.com/doc/refman/8.4/en/atomic-ddl.html) · [MySQL implicit commits](https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html)

1. Apply all preceding row batches. Confirm that the source and target started with the same partition layout and data. Review `partition.json` before applying each partition batch.
2. The loader stores the expected before and after layouts and row counts in `mariadb_binlog_progress.partition_pending`. It runs the ALTER in a session holding a stream lock, verifies the after state, then updates `mariadb_binlog_progress.row_streams` and clears the pending record.
3. After a disconnect, retry the same batch with the same flags. The loader either runs the ALTER from the recorded before state or records completion from the after state. If neither state matches, reconcile the target before retrying. A published export checkpoint tracks captured binlog events. The database checkpoint tracks what HeatWave applied.

Keep other applications from writing to or altering the target table while a partition batch is pending. Counts verify the number of removals, and the matching baseline establishes which rows should disappear. Exact count queries can scan large tables. Partition definitions using expressions, `RANGE COLUMNS`, `LIST`, `HASH`, subpartitions, or table-specific partition options fall outside this mode. The exporter stops on `PARTITION BY`, `EXCHANGE PARTITION`, and unrelated DDL. The complete sequence and recovery after a committed `TRUNCATE PARTITION` were tested on MariaDB 10.4.13 and HeatWave 8.4.13.

### Statement and native modes

The default statement exporter requires compatible SQL, schemas, and collations. It rejects row events and events requiring `LOAD DATA` side files. Workloads that depend on temporary tables or session state across batches are outside the tested workflow. Its checkpoint tracks exports. If a load fails, earlier transactions in the batch may already have committed, so reconcile the target before retrying.

`--native` preserves the MariaDB replay format for a MariaDB target. The native row replay tested against MySQL 8.0.46 failed. Use the row-to-SQL workflow for supported row changes going directly into HeatWave.

## Full dump with MySQL Shell

MySQL Shell 26.10 successfully dumped application schemas from MariaDB 10.4.13 in testing. Shell classifies that MariaDB version as a MySQL 5.6-family source, so it skips some MySQL upgrade checks. The load script enables `ignoreVersion` only for dumps identified as MariaDB. Use the HeatWave compatibility check and a dry-run load, then validate the schema and data on the target. MariaDB-specific engines, collations, and SQL constructs can still require changes. [MySQL Shell dump requirements](https://dev.mysql.com/doc/mysql-shell/26.10/en/mysql-shell-utilities-dump-instance-schema.html) · [MySQL Shell load options](https://docs.oracle.com/cd/E17952_01/mysql-shell-8.4-en/mysql-shell-utilities-load-dump.html)

The verified HeatWave load included rows, a view, a routine, a trigger, a disabled event, and one explicitly selected application account created locked. MySQL Shell cannot export MariaDB accounts through its native `users` option. The separate account manifest handles only selected application accounts and supported schema and table grants. Password hashes, global privileges, and roles need a separate migration plan. [Full dump commands](../README.md#full-mariadb-dump-and-load-with-mysql-shell)
