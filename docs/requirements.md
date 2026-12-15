# MariaDB to HeatWave requirements

The verified deployment used MariaDB Community **10.4.13**, MySQL Community **8.0.46**, and standalone OCI HeatWave **8.4.13**. The requirements below cover local installation, managed replication through the MySQL relay, and direct incremental load into HeatWave.

## Oracle Linux 9 host

- Use an Oracle Linux 9 **x86_64** host. Run the numbered scripts as the same regular Linux account. Use `sudo` for package installation and any required host firewall changes.
- Keep the checkout in a writable path without spaces. The generated configurations use absolute paths. Allow disk space for the downloaded archives, installed binaries, data, retained binlogs, and export batches.
- Allow outbound HTTPS, DNS resolution, and trusted CA certificates for the archive downloads. Install Bash, Python 3.9 or later, GNU coreutils, and `util-linux` for `flock`. The row exporter and loader use Python's standard library.
- Keep runtime binaries, instance configurations, data, logs, and sockets in the repository's ignored `repo/`, `etc/`, `data/`, `logs/`, and `run/` directories, including their equivalents under `mysql80/`.

### Install OS packages

Install the MariaDB runtime dependencies and tools with `dnf`.

```bash
sudo dnf install -y bash ca-certificates coreutils curl python3 tar gzip \
  util-linux gnutls libaio libxcrypt-compat
```

Install the MySQL runtime dependencies for the relay or for the standalone client used in HeatWave loads.

```bash
sudo dnf install -y bash ca-certificates coreutils curl python3 tar gzip xz \
  util-linux libaio libstdc++ numactl-libs openssl
```

If `ldd` reports missing `libncurses.so.5` or `libtinfo.so.5` for the selected archive, install the compatibility libraries. Older MariaDB archives and some MySQL 8.0 minimal archives use these libraries. [Oracle Linux 9 repositories](https://public-yum.oracle.com/oracle-linux-9.html)

```bash
sudo dnf install -y oracle-epel-release-el9
sudo dnf --enablerepo=ol9_developer_EPEL install -y ncurses-compat-libs
```

### Prepare the instances

1. Install the chosen Linux tarball with the numbered installer. MariaDB installs under `repo/mariadb-<version>/` and MySQL under `mysql80/repo/mysql-<version>/`.
2. Configure each instance with a unique name, port, and data directory. Select the installed runtime in the configuration and choose the bind address, error log, and binary logging settings appropriate for the workflow.
3. Initialize the selected data directory before starting its instance. Start and stop with that same configuration. The scripts use the selected runtime binaries explicitly.

See the [MariaDB setup](../README.md#repository-local-mariadb-on-oracle-linux-9) and [MySQL 8.0 setup](../mysql80/README.md#first-run) for the numbered commands.

## Managed inbound replication

| Component | Prerequisites |
| --- | --- |
| MariaDB write source | Enable binary logging, set `binlog_format=ROW` and `binlog_annotate_row_events=OFF`, and use a unique `server_id`. Keep binlogs long enough for the relay to resume. |
| MySQL relay | Use a different `server_id`, enable binary logging with `binlog_format=ROW`, set `gtid_mode=ON_PERMISSIVE` and `log_replica_updates=ON`, and follow MariaDB by binlog file and position. Seed the relay at a consistent MariaDB position. |
| HeatWave inbound channel | Seed HeatWave from the relay or reconcile it to a verified **relay** binlog position. Use the MySQL relay as the source, require TLS, and use a dedicated TLS-enabled relay account with `REPLICATION SLAVE` and `REPLICATION CLIENT`. For the tested standalone target, use file-and-position replication with the HeatWave target UUID for anonymous transactions. |
| Network access | The relay must reach the MariaDB source port. HeatWave must reach the relay's private endpoint. Allow the selected ports through the applicable OCI network rules and host firewall. The tested ports were `4316` for MariaDB and `3307` for the relay. |
| OCI administration | To manage the channel with the OCI CLI, run it on a Compute instance authorized to read and update the channel with `--auth instance_principal`. |

The direct MariaDB channel hit HeatWave applier error `1782`. The tested workaround sends the stream through the MySQL relay. [Direct replication blocker](limitations.md#direct-replication-from-mariadb-10413-to-heatwave-8413) · [Relay configuration](../README.md#relay-and-channel-settings) · [Oracle channel prerequisites](https://docs.oracle.com/en-us/iaas/mysql-database/doc/creating-replication-channel.html)

## Incremental export and direct load

- Run `08-dump-binlog.sh` with a MariaDB `IP:PORT` or `HOST:PORT` and a login supplied through `--source-user`. The export host needs a local MariaDB client runtime under `repo/`, TCP access to the source, and enough disk space for the downloaded binlogs and completed batches. On MariaDB 10.4, the login needs `REPLICATION SLAVE` and `REPLICATION CLIENT`, plus access to inspect selected table definitions for row export. The password is prompted for unless `MARIADB_PASSWORD` is supplied. Use `--source-ssl-ca FILE` to verify the source certificate and hostname. [MariaDB binlog client options](https://mariadb.com/docs/server/clients-and-utilities/logging-tools/mariadb-binlog/mariadb-binlog-options)
- Start at a MariaDB transaction boundary where the target data matches the source, and retain enough binlog history for subsequent runs. Keep the source endpoint stable so the scripts reuse the same checkpoint. If exporting on the source host by local instance name, the scripts use its Unix socket and require read access to retained binlog files.
- Keep an installed MySQL 8.0 client under `mysql80/repo/` on the load host. The loader's version argument selects that **local client**, such as `8.0.46`. The load host must reach the HeatWave SQL endpoint over TLS on its configured port, usually `3306`. The relay server can be offline.
- For row export, use `binlog_format=ROW`, `binlog_row_image=FULL`, and `binlog_checksum=CRC32`. Select InnoDB tables from one schema with primary keys. Prepare matching target column and key definitions, compatible collations and foreign keys, and no target triggers on selected tables. Include any cascading parents in the selection.
- Use a target SQL account that can inspect the selected tables and their triggers, apply the required DML, and create and update `mariadb_binlog_progress.row_streams`. For partition DDL, it also needs permission to run the applicable `ALTER TABLE` and create and update `mariadb_binlog_progress.partition_pending`.
- For partition maintenance, start with an existing InnoDB table and matching single-column `RANGE` layouts. Opt in with `--partition-ddl` on export and load. Review `partition.json` and use `--allow-partition-data-loss` when loading `DROP` or `TRUNCATE PARTITION`. Keep other writers and schema changes off the target table while a partition operation is pending.
- Load batches in sequence and track the last applied **target** checkpoint separately from export progress. The statement workflow requires a statement-only range. Pause or reconcile the managed channel during a cutover so the same changes are applied once.

See the [export and load commands](../README.md#incremental-binlog-sql-for-mysql), [supported data types](limitations.md#supported-data-types), and [partition recovery](limitations.md#partition-checkpoints-and-recovery).

## Full dump and load with MySQL Shell

- Install MySQL Shell with `10-install-mysqlsh.sh` on the Linux x86_64 export host and load host, or use the same host for both. The installer needs outbound HTTPS to Oracle's catalog and CDN, and uses `curl`, `tar`, `gzip`, Python, `flock`, and `md5sum`.
- Run the export against a running MariaDB instance using `IP:PORT` and `--source-user`, or use a local instance name to connect through its Unix socket. The login needs read access to the selected schemas and stored objects, plus the privileges for a consistent MySQL Shell dump, including the brief read lock. Exporting application grants requires a MariaDB client runtime and permission to run `SHOW GRANTS` for the selected accounts. Keep schema changes paused during the dump and retain the complete output directory.
- For HeatWave, run the load from a host that can reach its SQL endpoint and create the dump with `--heatwave`. Use the actual target release for `--target-version`. The target account needs the privileges to create the schemas and requested objects and write their data. The target must allow `local_infile`; enable it only on a trusted target. [MySQL Shell dump requirements](https://dev.mysql.com/doc/mysql-shell/26.10/en/mysql-shell-utilities-dump-instance-schema.html) · [MySQL Shell load requirements](https://docs.oracle.com/cd/E17952_01/mysql-shell-8.4-en/mysql-shell-utilities-load-dump.html)
- If loading selected application accounts, use a target administrator that can check account existence, create locked users, and apply the requested application grants. Plan to assign new passwords and unlock those users after migration.

See the [full dump and load commands](../README.md#full-mariadb-dump-and-load-with-mysql-shell).
