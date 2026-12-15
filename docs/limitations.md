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

### Mixed logging

With `binlog_format=MIXED`, MariaDB can log statement events and row events in the same transaction. The default exporter rejects row events, and `--row` rejects statement events. Switching modes between batches cannot replay a mixed transaction. Use the relay for that range, or reconcile HeatWave from a consistent snapshot and start a fresh row export at the matching MariaDB position. Changing the source format affects future events only. [MariaDB mixed logging](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats#mixed-logging)

### Row mode and supported objects

The row exporter is scoped to the original MariaDB 10.4 `employees.employees` InnoDB table with full row images and CRC32 binlogs. It accepts the six non-null columns in their original order.

| Columns | Supported definition |
| --- | --- |
| `emp_no` | Signed `INT` primary key |
| `birth_date`, `hire_date` | `DATE` |
| `first_name`, `last_name` | `utf8mb4 VARCHAR(14)` and `utf8mb4 VARCHAR(16)` respectively |
| `gender` | `ENUM('M','F')` |

The schema check rejected `BIGINT`, unsigned `INT`, `DATETIME`, `DECIMAL`, `VARBINARY`, nullable columns, and an added JSON column in testing. The exporter stops on changes to other tables, DDL, and unsupported events. Views, triggers, and routines are outside the row workflow. The loader checks update and delete before-images and commits the batch and target checkpoint together.

### Partition maintenance

| Operation | Validation result |
| --- | --- |
| `INSERT`, `UPDATE`, `DELETE` on a pre-created `RANGE(emp_no)` table | Replayed into HeatWave 8.4.13 using the sample column layout and matching partition definitions. The test included a primary-key update that moved a row between partitions. |
| `CREATE TABLE ... PARTITION BY RANGE` | Rejected by `--row` as DDL. Executed separately on HeatWave 8.4.13. |
| `ADD PARTITION`, `REORGANIZE PARTITION`, `DROP PARTITION`, `TRUNCATE PARTITION` | Rejected by `--row` with its checkpoint unchanged. The commands executed separately on HeatWave 8.4.13. The default exporter exported the DDL-only range, which replayed on scratch MySQL 8.0.46. |

MariaDB logs partition DDL as statements even with `binlog_format=ROW`. `DROP PARTITION` and `TRUNCATE PARTITION` removed rows through DDL in the test, so the binlog contained no individual delete events for the row loader. Applying that DDL separately does not move the row checkpoint. Use the relay for ongoing replication across partition maintenance, or reconcile the target and start a fresh row stream from a verified boundary. [MariaDB binary log formats](https://mariadb.com/docs/server/server-management/server-monitoring-logs/binary-log/binary-log-formats)

The partition test used an isolated table without foreign keys. In the live sample, `dept_emp`, `dept_manager`, `salaries`, and `titles` reference `employees`. MySQL 8.4 prevents partitioning InnoDB tables referenced by foreign keys. [MySQL partitioning restrictions](https://dev.mysql.com/doc/refman/8.4/en/partitioning-limitations.html)

### Statement and native modes

The default statement exporter requires compatible SQL, schemas, and collations. It rejects row events and events requiring `LOAD DATA` side files. Workloads that depend on temporary tables or session state across batches are outside the tested workflow. Its checkpoint tracks exports. If a load fails, earlier transactions in the batch may already have committed, so reconcile the target before retrying.

`--native` preserves the MariaDB replay format for a MariaDB target. The native row replay tested against MySQL 8.0.46 failed. Use the row-to-SQL workflow for supported row changes going directly into HeatWave.
