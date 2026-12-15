# MySQL Community 8.0 on Oracle Linux 9

Run the scripts from `mysql80/` as the same regular Linux account. They use Oracle's Linux x86_64 generic tar packages and unpack each selected version under `mysql80/repo/mysql-8.0.x/`. The folder has its own instance configs, data, logs, and sockets, and the runtime directories are ignored by Git.

```bash
sudo dnf install -y curl python3 tar gzip xz util-linux libaio libstdc++ numactl-libs openssl
```

Some generic packages, including the 8.0.46 minimal tarball, need `libncurses.so.5` and `libtinfo.so.5`. Oracle Linux 9 provides both through its EPEL compatibility package.

```bash
sudo dnf install -y oracle-epel-release-el9
sudo dnf --enablerepo=ol9_developer_EPEL install -y ncurses-compat-libs
```

| Script | What it does |
| --- | --- |
| `01-install-mysql.sh` | Lists current and archived MySQL Community 8.0 GA releases from Oracle. Choose a version in the numbered menu, pass an exact version, or use `--list` to print the versions. Downloads the selected Linux x86_64 tarball and checks Oracle's published MD5 before extracting. Prefers a minimal tarball when available. |
| `02-configure-mysql.sh` | Prompts for a config name, installed version, data directory, TCP port, bind IPv4 address, and binary logging. Writes `etc/<name>.cnf`; defaults to TCP port `3307` and listens on all IPv4 interfaces. Enter the IPv4 loopback address for local TCP only. |
| `03-init-mysql.sh` | Initializes database files using the selected config's `basedir` and `datadir`. MySQL writes the temporary local root password to the private initialization log printed by the script. |
| `04-start-mysql.sh` | Starts the selected config in the background. Requires an initialized data directory. |
| `05-stop-mysql.sh` | Gracefully stops the selected instance. |
| `06-install-sample-db.sh` | Imports Sakila, World, World X, or Employees into a running instance. Use `--list` to see the sample names. |
| `07-create-myroot.sh` | Optionally creates `'myroot'@'%'` with global privileges and grant authority, and prints the generated password once. |

## First run

```bash
./01-install-mysql.sh --list
./01-install-mysql.sh
./02-configure-mysql.sh
./03-init-mysql.sh etc/demo.cnf
./04-start-mysql.sh etc/demo.cnf
```

Name the configuration `demo` for these examples, or substitute your instance name. To download a particular release without the menu, use `./01-install-mysql.sh 8.0.46`. Initialization, startup, and shutdown also accept the instance name or open a numbered config menu when no name is supplied.

On first start, use the connection command printed by `04` and the temporary password from the initialization log. Set the local root password before importing a sample or creating a remote administrator.

```sql
ALTER USER 'root'@'localhost' IDENTIFIED BY 'replace-with-a-strong-password';
```

```bash
./06-install-sample-db.sh etc/demo.cnf sakila
./07-create-myroot.sh etc/demo.cnf
./05-stop-mysql.sh etc/demo.cnf
```

For remote access, set `MYSQL_HOST` to the server's hostname and use its configured port. Restrict inbound access to trusted client networks when binding to all interfaces.

```bash
/path/to/mysql --no-defaults --protocol=tcp -h "$MYSQL_HOST" -P 3307 -u myroot -p --ssl-mode=REQUIRED
```

A MySQL data directory belongs to its own instance and version. Use a fresh data directory when testing a different version independently. The X Plugin is disabled in generated configs so instances use only the configured classic TCP port.

For the verified file-and-position replica configuration and recovery steps, see [MariaDB to MySQL row replication](../README.md#mariadb-to-mysql-row-replication).

For the relay settings and the direct MariaDB channel failure, see [HeatWave 8.4.13 inbound replication](../README.md#heatwave-8413-inbound-replication).

[Oracle MySQL generic binary installation](https://dev.mysql.com/doc/refman/8.0/en/binary-installation.html) · [Initializing MySQL](https://dev.mysql.com/doc/refman/8.0/en/data-directory-initialization.html) · [MySQL Community archives](https://downloads.mysql.com/archives/community/)
