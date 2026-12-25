# Lab: mysql-single

A single Percona Server for MySQL 8.4 server in a private subnet, monitored by PMM 3, under the production traffic of a simulated sportsbook: players betting on live matches, an odds feed, and the back office's batch jobs. It is built for practising backups: XtraBackup full and incremental backups, MySQL Shell dumps and binlog backups, with a local backup disk and an S3 bucket. The tools are installed; taking the backups is yours to do.

A replica is there on demand, only for the tests that need one: see [A replica, on demand](#a-replica-on-demand). So is ProxySQL, set up as in production: see [ProxySQL, on demand](#proxysql-on-demand).

## What it deploys

- **VPC** `10.0.1.0/24`: one public subnet, two private subnets in two availability zones, and a NAT gateway. It does not overlap with postgresql-single, so both labs can run at the same time.
- **mysql-source**: Percona Server for MySQL 8.4 in private subnet 1, on a t3.medium (4 GB: unlike PostgreSQL, MySQL keeps its cache in its own memory, so 2 GB is too little). Two extra encrypted gp3 disks:
  - **`/var/lib/mysql`** (20 GB): the data and the binlogs, as on the production servers.
  - **`/backup`** (20 GB): a local copy of the backups before they go to S3.
  
  Also installed: Percona XtraBackup 8.4, MySQL Shell, Percona Toolkit, the AWS CLI, Dolphie to watch MySQL live, and node_exporter for Prometheus.
- **mysql-pmm**: PMM 3 (Docker) in the public subnet, also the SSH jump host and the application side: the [sportsbook application](../../tools/sportsbook/README.md), Liquibase with the [sportsbook database's migrations](../../schema/sportsbook/README.md), and the MySQL client. Next to PMM, [Prometheus and Grafana](#prometheus-and-grafana) in Docker. SSH and the UIs accept connections only from your `admin_cidr`.
- **Backup bucket** and an IAM role for `mysql-source`: it may read, write and delete in `s3://<bucket>/mysql/` and nowhere else, only from the VPC. The bucket is destroyed with the lab. The bucket's settings are the same as in [postgresql-single](../postgresql-single/README.md#backups-pgbackrest-and-the-s3-bucket).

Both servers run Rocky Linux 10. Change the types with `mysql_instance_type` and `pmm_instance_type` in `terraform.tfvars`, and the disks with `mysql_data_volume_size` and `mysql_backup_volume_size`.

**Cost:** about $0.15 per hour in us-east-1 while the lab runs (NAT gateway $0.045, two t3.medium $0.083, two public IPs $0.010, 70 GB of gp3 disks $0.008). CPU above the t3 baseline adds a few cents per hour with the default load. Backups in S3 cost $0.023 per GB-month: cents for a lab session. Always run `terraform destroy` when you're done.

## Before your first deploy

Run all commands from a Linux or macOS shell. On Windows, use Ubuntu on WSL (see the [root README](../../README.md#before-your-first-lab)).

1. Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` and set `aws_key_pair`, `admin_cidr` and `ssh_private_key_path`.
2. Add this line at the top of `~/.ssh/config` (this lab has its own file and host names, next to postgresql-single's):
   ```
   Include aws-mysql-single.conf
   ```
3. Install the Ansible collections the lab needs (once, and after they change):
   ```bash
   ansible-galaxy collection install -r labs/mysql-single/ansible/requirements.yml
   ```
4. Clone [dba-ops-scripts](https://github.com/xXSAPXx/dba-ops-scripts) next to this repository (`dba-ops-scripts/` beside `aws-dba-labs/`): the playbook takes the VM configuration script from there, and the backup and restore scripts for a replica (`dba_ops_scripts_dir` in `ansible/group_vars/all.yml`).

## Deploy

```bash
cd labs/mysql-single/terraform
terraform init
terraform apply

cd ../ansible
ansible-playbook site.yml
```

`terraform apply` also writes the SSH config (`~/.ssh/aws-mysql-single.conf`) and the Ansible inventory (`ansible/inventory.ini`). The playbook:
- installs MySQL, PMM and the tools, and generates the lab passwords into `ansible/credentials/`;
- sets up the MySQL server's VM with [`vm_config_v3.sh`](../../ansible/README.md#the-database-servers-vm-a-script-not-ansible) from dba-ops-scripts, and checks it at the end;
- registers MySQL in PMM;
- builds the sportsbook database with Liquibase as soon as MySQL is ready. The first run also generates its data (about 1 GB, 5 minutes), in the background while PMM, Prometheus and Grafana are set up and MySQL registers with PMM;
- starts the sportsbook application.

## Connect

```bash
ssh mysql-pmm                # PMM server / jump host / load generator
ssh mysql-source             # MySQL, through the jump host
```

- **On `mysql-pmm`:** `mysql` logs you in to `mysql-source` as `dba`, from `~/.my.cnf`.
- **On `mysql-source`:** `sudo mysql` logs you in as `root` over the socket, from `/root/.my.cnf`.

| User | From | Can | Password in `ansible/credentials/` |
|---|---|---|---|
| `root` | the server itself (socket) | everything | `mysql_root_password` |
| `dba` | the PMM server | everything | `mysql_dba_password` |
| `sbtest` | the PMM server | the `sbtest` database | `mysql_sbtest_password` |
| `pmm` | the server itself | read statistics, for PMM | `mysql_pmm_password` |
| `backup` | the server itself (socket) | what XtraBackup needs and no more | `mysql_backup_password` |
| `sb_migrator` | the PMM server | owns the `sportsbook` database, runs its migrations | `mysql_sb_migrator_password` |
| `sb_app`, `sb_feed`, `sb_batch`, `sb_reporting`, `sb_support` | the VPC: the PMM server, or ProxySQL | their role's privileges in `sportsbook` ([who may do what](../../schema/sportsbook/README.md#who-may-do-what)) | `mysql_sb_<name>_password` |
| `sb_probe` | the VPC | the `probe` database only: the availability probe's heartbeat | `mysql_sb_probe_password` |
| `proxysql_monitoring` | the VPC | `REPLICATION CLIENT` only: ProxySQL's monitor (connect, ping, replication lag) | `mysql_proxysql_monitoring_password` |
| `debezium` | the PMM server | change data capture: reads the binlog, and four tables for its full copy ([change data capture](#change-data-capture-on-demand)) | `mysql_debezium_password` |

`skip_name_resolve` is on, so accounts are matched by IP. The application's users and ProxySQL's monitor log in from the VPC (`10.0.1.0/24`), so through ProxySQL as well. `root`, `pmm` and `backup` log in from the server itself; everyone else only from the PMM server's private IP.

As in production, the application's users log in with `mysql_native_password` (old PHP clients), except `sb_reporting`, which uses `caching_sha2_password` like a newer application. MySQL 8.4 has that plugin off by default; `lab.cnf` turns it on.

### Prometheus and Grafana

Next to PMM on `mysql-pmm`, in Docker (one Compose project in `/opt/prometheus-grafana`): the stack your backup scripts report to, through node_exporter on `mysql-source`, and the sportsbook's metrics and dashboard.

| | URL (`terraform output`) | Login |
|---|---|---|
| Grafana 13.3 | `grafana_url`: `http://<pmm public IP>:3000` | `admin`, password in `ansible/credentials/grafana_admin_password` |
| Prometheus 3.15 | `prometheus_url`: `http://<pmm public IP>:9090` | none; only your IP reaches it |

- **Prometheus** scrapes every 15 s and keeps 1 day: itself, Grafana, node_exporter (job `node`), and the sportsbook's workload and probe on `mysql-pmm` (jobs `sportsbook-workload` and `sportsbook-probe`). No alert rules yet.
- **The lab's servers** are found through the EC2 API by their `Lab` tag (EC2 service discovery): no IP in the configuration, and a new server (a replica) is scraped by itself. The `node` job takes every server found except the PMM server and the ProxySQL nodes, which run no node_exporter, and labels each with its EC2 `Name` (`instance="mysql-source"`). The `proxysql` job reads ProxySQL's own metrics from the nodes named `proxysql-*`, whenever they exist ([ProxySQL, on demand](#proxysql-on-demand)). *Status → Service discovery* shows every server found and which ones a job drops. The PMM server's IAM role (`mysql-single-monitoring`) may only list the instances.
- **node_exporter** on `mysql-source` (EPEL package `node-exporter`, service `prometheus-node-exporter`, port 9100): the server's CPU, memory, disks and network, and through its textfile collector every `*.prom` file in **`/var/lib/node_exporter/textfile_collector`**, the directory your backup scripts write their metrics to. A metric line's own `instance` label shows up as `exported_instance`; the target's `instance` is the server's name. The mysqld exporter comes later; PMM has MySQL's metrics.
- **Grafana** has Prometheus as its data source, and the dashboard **Lab → Lab: Sportsbook**: the database's availability as the application sees it, and the sportsbook's traffic ([the dashboard](../../tools/sportsbook/README.md#the-dashboard)). The lab's dashboards come from files (`prometheus_grafana_dashboards`); edits in Grafana are kept until the file in the repo changes. The sportsbook marks outages, kick-offs and batch jobs on it.
- On the server: `docker logs prometheus`, `docker logs grafana`. Changes to the configuration belong in the role (`ansible/roles/prometheus_grafana`): the playbook overwrites them, checks `prometheus.yml` with `promtool` and restarts what changed.

### Slow queries in PMM

The company's real-time view of slow queries, as it runs in production: a PMM custom query and its dashboard. They are kept unchanged here, so that each improvement can be compared with what production runs.

- **The custom query** `mysql_processlist_status_custom_metric` reads `performance_schema.processlist` every 10 s (PMM's medium resolution). It reports each statement in `sportsbook` that has run longer than its limit, with its ID, user, host, state and first 120 characters as labels, and how long it has run as the value (`mysql_processlist_status_custom_metric_TIME`).
  - On `mysql-source`: SELECT over 60 s, UPDATE and INSERT over 5 s (except `sb_batch`), DELETE over 5 s, ALTER over 10 s.
  - On the replica: SELECT over 180 s, or over 1000 s for `sb_reporting`.
  - The files are in `ansible/pmm-custom-queries/`. They are installed as `/usr/local/percona/pmm/collectors/custom-queries/mysql/medium-resolution/queries-mysqld.yml` (`pmm_client_custom_query_files`). Only the database and user names are changed to the sportsbook's. PMM picks up a changed file without a restart.
- **The dashboard Lab → Slow Queries in Real-Time** in PMM shows whether slow queries are running, how many, and by which user. It lists the slowest statements from Query Analytics, each linked to QAN, and the details of each running one.
  - The file `ansible/pmm-dashboards/slow_queries_real_time.json` is production's export, unchanged. At the upload, the playbook replaces its two data sources with this PMM's (`pmm_server_dashboards`).
  - Every run uploads it if PMM's copy is different, so a re-run replaces changes made in PMM. Save them to the file first.
- **One service at a time**, by design: with **Service Name** on *All* (the default), the Query Analytics panel fails. Pick a service.
- **Known problem, as in production:** **Slow Queries By User** hides every user except `admin` (a saved legend override).

### Slow queries and lock waits in PMM, version 2

Version 2 of the custom query and its dashboard, installed next to production's: both run on the same statements, so they can be compared. One query file for the source and the replicas.

- **The custom queries** (`ansible/pmm-custom-queries/v2/queries-mysqld-v2.yml`, installed as `…/medium-resolution/queries-mysqld-v2.yml` on both servers) run every 10 s. Their settings, the database, the reporting user and the limits, are in the first line of each query.
  - `mysql_slow_statements_v2_SECONDS`: each statement a client sent that is still running past its limit. The class comes from the statement's type in performance_schema, not from its text, so a `SELECT … FOR UPDATE` is not an UPDATE and an `INSERT … SELECT` is not a SELECT.

    | Class | Statement types | Limit |
    |---|---|---|
    | DQL | `select` | 60 s; `sb_reporting`'s 300 s |
    | DQL, `LOCKING=yes` | `SELECT … FOR UPDATE / FOR SHARE` | 5 s |
    | DML | `insert`, `update`, `delete`, `replace`, `load`, and their multi-table and `… SELECT` forms | 5 s |
    | DDL | `alter`, `create`, `drop`, `rename`, `truncate` | 5 s |
    | other | everything else, e.g. `CALL` | 60 s |

    Prepared statements (the binary protocol of Java and Go drivers, or SQL's `EXECUTE`) have no type in performance_schema: theirs is the first word of their text, and their type ends in `(prepared)`. Labels: the ID, user, host without its port, database, class, type, locking, state, digest (Query Analytics' query ID) and the first 120 characters of the statement.
  - `mysql_lock_waits_v2_SECONDS` (and `…_BLOCKER_TRX_SECONDS`, `…_BLOCKERS`): each statement in `sportsbook` that has run at least 1 s and waits for an InnoDB row lock or a table's metadata lock, with what blocks it. The blocker's ID, user and host; whether it is running or idle in its transaction; its statement, or the last one it ran when idle; how long its transaction has been open. For a metadata lock: the table, the lock, and the holder with the oldest transaction (HOLDERS: how many hold one). For a row lock: the tables the waiting statement has open, without the lock mode.
  - **Low risk, so they cannot make an incident worse.** They read performance_schema's memory only, never `data_locks` or `INNODB_TRX`, which walk InnoDB's lock system. `data_lock_waits`, which does too, is read only for sessions whose statement has run at least 1 s, so never in normal operation. `MAX_EXECUTION_TIME(1000)` stops either query after 1 s. Replication's own threads are left out.
  - **Before production:** set the database and the reporting user in each query's first line (production: `sportsbook_updated`, `orbit-cube`). Check that the performance_schema consumers they read are on, as they are by default: `SELECT NAME, ENABLED FROM performance_schema.setup_consumers WHERE NAME IN ('events_statements_current', 'events_transactions_current');`
- **The dashboard Lab → Slow Queries in Real-Time v2** (`ansible/pmm-dashboards/slow_queries_real_time_v2.json`), one service at a time:
  - Slow statements and lock waits now, by class, user and table.
  - **Running now** (the last scrape) and **in the time range**, for statements and for lock waits. A statement links to Query Analytics by its digest (a prepared statement has none while it runs).
  - Production's Query Analytics panel, with version 2's limits. Query Analytics from performance_schema has no user, so `sb_reporting`'s 300 s does not apply there: its long reports are listed too.

### Watch MySQL live: Dolphie

[Dolphie](https://github.com/charles-001/dolphie) is a terminal dashboard of the server, refreshed every second: the processlist, open transactions and their locks, InnoDB, replication, and graphs of the server's metrics. PMM shows the history; Dolphie shows this second. On `mysql-source`:

```bash
sudo -i dolphie                                          # dashboard and processlist; ? opens the command list
sudo -i dolphie --panels dashboard,processlist,graphs,metadata_locks
sudo -i dolphie --show-trxs-only                         # only sessions with an open transaction
sudo -i dolphie --filters time=2                         # only statements running 2 s or longer
```

It logs in as `root` over the socket, from `/root/.my.cnf`. To keep a record of an incident, start it with `--record --replay-dir /root/dolphie-replays`, and look through it later with `--replay-file`.

## How MySQL is set up

The settings are in `/etc/my.cnf.d/lab.cnf`, sized from the server's RAM and commented. Re-running the playbook overwrites manual changes there; `SET PERSIST` survives.

| What | Where / value |
|---|---|
| Data | `/var/lib/mysql` (its own disk) |
| Binlogs | `/var/lib/mysql/mysql-bin.NNNNNN`, kept 3 days, `sync_binlog = 1` |
| GTIDs | on (`gtid_mode`, `enforce_gtid_consistency`), ready for a replica |
| Error log | `/var/log/mysqld.log` |
| Slow log | `/var/lib/mysql/mysql-source-slow.log`, statements over 0.5 s |
| Audit log | `/var/log/mysql/audit.log` (JSON), Percona's `audit_log_filter` component with the filter `ddl_dcl_only` for every account: DDL, DCL and admin commands (`GRANT`, `ALTER USER`, `FLUSH`, `KILL`...), with who, when and from where. Also any statement refused for a missing privilege (errors 1044, 1142, 1143, 1227, 1370), with its error code and, for queries, its text. No other DML or SELECTs, no logins. A new file every 100 MB, 1 GB kept |
| Buffer pool | about half the RAM (1.6 GB on the t3.medium: the 1 GB of sportsbook data fits) |
| Temporary tables | `temptable_max_ram` about 1/16 of the RAM (192 MB), instead of 8.4's default of at least 1 GB, which stalled a 2 GB server |
| Memory allocator | jemalloc, loaded by the [VM configuration script](../../ansible/README.md#the-database-servers-vm-a-script-not-ansible) |
| Telemetry | off: Percona's agent and `percona_telemetry_disable` |
| Durability | `innodb_flush_log_at_trx_commit = 1` and `sync_binlog = 1` |
| Password policy | `validate_password` on, policy `LOW`: 8 characters or more. MEDIUM (the default) also requires a digit, both cases and a special character, which the generated passwords may lack |
| Logins | `mysql_native_password` on, as in production (off by default in 8.4): the application's users log in with it. New accounts still get `caching_sha2_password` |

PMM's Query Analytics reads the statements from the Performance Schema.

## The traffic: a sportsbook

The [sportsbook application](../../tools/sportsbook/README.md) runs on `mysql-pmm` as the service `sportsbook-workload`, next to its availability probe `sportsbook-probe`, which writes a heartbeat four times a second and measures every outage. Watch both on **Lab → Lab: Sportsbook** in Grafana.

- **Players:** about 80 requests a second, more after each kick-off. They browse, follow live odds, log in, bet, cash out, deposit and withdraw.
- **An odds feed:** matches kick off every 10 minutes and last 15. Odds move, goals suspend markets, and full time decides every bet.
- **Batch jobs and reports:**
  - settlement pays out the winners in one big transaction per match;
  - withdrawals, bonuses and the leaderboard run on schedules;
  - a regulatory report holds one snapshot open for 5 minutes.

```bash
sportsbook load status                  # rates, live matches, running jobs
sportsbook load kickoff 10              # kick off 10 matches now: the players surge
journalctl -u sportsbook-workload -f
sportsbook outages                      # every outage the probe measured, to the 0.25 s
```

**Exercises are built in:** a query without a fitting index, and six slow queries of the back office, which you start with `sportsbook load back-office on` (`off` stops them). Find them in Query Analytics and fix them ([the database's exercises](../../schema/sportsbook/README.md#exercises-the-built-in-flaws)).

Every bet, win, deposit and withdrawal is in the ledger, and the wallets always add up to it. The same check after a restore shows whether the restored copy is consistent ([the database](../../schema/sportsbook/README.md)).

**sysbench on demand:** `ansible-playbook sysbench.yml` adds a synthetic `oltp_read_write` load in its own `sbtest` database (8 tables of 1,000,000 rows, 50 transactions a second), for example to compare throughput before and after a configuration change. `sudo systemctl stop sysbench-workload` on `mysql-pmm` stops it.

## Backups

Taking backups is yours to practise. The lab gives you:

- **The tools on `mysql-source`:** `xtrabackup` (Percona XtraBackup 8.4: full and incremental physical backups, while MySQL runs), `mysqlsh` (MySQL Shell: `util.dumpInstance()` and `util.loadDump()`), and `aws` (the AWS CLI).
- **A backup user** with only the privileges XtraBackup needs: `backup`, over the socket. `sudo xtrabackup` without `--user` logs in as root from `/root/.my.cnf` instead.
- **The local backup disk** at `/backup`, and the server's S3 folder. Both are in every login shell as `$BACKUP_DIR` and `$BACKUP_S3` (`s3://<bucket>/mysql`), also after `sudo -i`.
- **S3 access through the server's IAM role:** no keys on the server. `aws s3 ls "$BACKUP_S3/"` works from the start.
- **A backup encryption key** in Secrets Manager, `mysql-single/backup-encryption-key`: 32 letters and digits, for `xtrabackup --encrypt=AES256` and `xbcrypt`. The server reads it through its IAM role: `aws secretsmanager get-secret-value --secret-id mysql-single/backup-encryption-key --query SecretString --output text`. AWS generated the value; it is not in Terraform's state.

The bucket keeps whatever you put there until the lab is destroyed: delete old backups yourself. Overwritten and deleted files stay recoverable as older versions for 7 days.

**The binlogs** are where the binlog backup script in `dba-ops-scripts` expects them: in `/var/lib/mysql`, named `mysql-bin.NNNNNN`.

**The backup scripts for this lab** are the AWS versions in `dba-ops-scripts` (`mysql_prod_backup_scripts/`): `mysql_backup_v3_aws.sh` (full backups) and `mysql_binlog_backup_v2_aws.sh` (binlogs). They are the production scripts with the upload to S3 instead of Google Cloud Storage. Before the first run, set `S3_BUCKET` at the top of each: `$BACKUP_S3` for the full backups, `$BACKUP_S3/binlog_backups` for the binlogs. They log in to MySQL with `--login-path=local`, which falls back to root's `/root/.my.cnf` here.

## A replica, on demand

For the tests that need one: `mysql-replica`, the same server as `mysql-source` (type, disks, IAM role), replicating from it. It is off by default, so a normal deploy takes no longer and costs no more.

```bash
cd labs/mysql-single/terraform
terraform apply -var mysql_replica=true    # adds only mysql-replica: mysql-source is not touched
cd ../ansible
ansible-playbook site.yml                  # sets it up, then builds the replication (replica.yml, at the end)
ssh mysql-replica
```

A plain `terraform apply` removes it again, and only it. PMM then keeps `mysql-replica` as a node that is down: remove it in PMM (*Inventory*), or the next replica's registration replaces it. **Cost:** about $0.05 per hour more while it runs (a t3.medium and 50 GB of gp3).

`replica.yml` builds it from a backup, with the production scripts: the AWS ones from `dba-ops-scripts`, which must be next to this repository on your machine (`dba_ops_scripts_dir` in `group_vars/all.yml`). A copy already in `/opt/scripts` is kept; only its bucket is set.
1. **On the source:** the replication user `repl`, TLS only (`REQUIRE SSL`), from the replica's IP only. Then the backups to build from: the latest full backup in `$BACKUP_S3` and the incremental backups after it. Only if there is no full backup yet, `mysql_backup_v3_aws.sh --xtrabackup` takes one (about 20 seconds).
2. **On the replica:**
   - `mysql_restore_v2_aws.sh` restores them, and MySQL comes up closed.
   - It is made read-only (`super_read_only`, persisted) before it opens.
   - Its GTIDs must match the backup's.
   - Replication starts with GTIDs (`SOURCE_AUTO_POSITION = 1`) over TLS (`SOURCE_SSL = 1`), and the source's binlogs since the backup catch it up.
   - When the source is down, the replica tries to reconnect every 10 s without a limit (`SOURCE_CONNECT_RETRY = 10`, `SOURCE_RETRY_COUNT = 0`). MySQL 8.4's defaults give up after 10 tries, one a minute.
3. **PMM and Prometheus:** the replica in PMM; Prometheus finds it by itself.

TLS: the connection is encrypted, and the source refuses `repl` without TLS. The replica does not check the source's certificate, so a rebuilt source needs nothing copied to its replicas.

A replica that is replicating already is left alone. To build it again from a newer backup, remove it and add it again. Its own backups, if you run the scripts there, go to `s3://<bucket>/mysql/mysql-replica` (`$BACKUP_S3` on the replica).

## ProxySQL, on demand

As in production: ProxySQL 3.0.2 on three nodes behind an internal TCP load balancer, and the application connects to the load balancer's name on port 3306. It is off by default.

```bash
cd labs/mysql-single/terraform
terraform apply -var mysql_replica=true -var proxysql=true   # with the replica: ProxySQL sends the reads there
cd ../ansible
ansible-playbook site.yml      # ends with the replica (replica.yml), ProxySQL (proxysql.yml), the sportsbook through it
ssh proxysql-1
```

`site.yml` installs and first starts the ProxySQL nodes in its first play, next to MySQL, and registers them with PMM while the sportsbook's data loads. Only their configuration check and the application's start wait until the end, after the replica, so ProxySQL adds little to the deploy time.

A plain `terraform apply` removes the nodes, the load balancer and the DNS zone again. Removing only the replica (`terraform apply -var proxysql=true`) keeps ProxySQL running, as an incident drill: the replica's name stops resolving and the source takes all the reads.

**What Terraform adds** (`terraform/proxysql.tf`):
- **`proxysql-1` and `proxysql-3` in us-east-1a, `proxysql-2` in us-east-1b:** Ubuntu 24.04 (production: 22.04), t3.small, a 10 GB disk.
- **An internal NLB, `proxysql.lab.internal:3306`,** forwarding to 3306 on the nodes. Production has a GCP internal passthrough load balancer here.
  - Health check: TCP on 3306 every 5 s. A node that fails it twice gets no new connections.
  - Cross-zone: the three nodes share the traffic evenly.
  - Idle connections are dropped after 600 s, GCP's default; AWS's own default is 350 s.
- **A private DNS zone `lab.internal`,** only in the lab's VPC: `mysql-source`, `mysql-replica` (while it exists) and `proxysql`. ProxySQL connects to MySQL by these names, as production's file names its servers.
- **A security group:**
  - 3306 is open to the VPC;
  - 6070 (the metrics) only to the PMM server;
  - SSH goes through the jump host;
  - 6032 (the admin interface) stays closed, since its admin login works only on the node itself.

**The configuration, the company's way.** `ansible/roles/proxysql/templates/proxysql.cnf.j2` is production's `proxysql.cnf`, unchanged except for:
- **The servers:**
  - hostgroup 1 (writes) is `mysql-source`;
  - hostgroup 2 (reads) is the replica (weight 1000) and the source (weight 100), which takes all the reads when the replica lags or is gone.

  Production has two replicas, and a third one `OFFLINE_HARD`.
- **`max_replication_lag` 15 s,** where production has 60 s. A stopped replica reports no lag, which counts as 61 s (`monitor_slave_lag_when_null`), so it is out at the next check, within about 10 s.
- **Connection caps per server (`max_connections` in `mysql_servers`).** Production has none, so each node may open ProxySQL's default of 1000 connections per server and hostgroup.
  - All three nodes together use at most 80% of MySQL's `max_connections` (200): 53 per node and server.
  - The source is in both hostgroups, with its own cap in each, so its 53 are split: 35 for writes, 18 for reads.
  - The other 20% stay free for what connects to MySQL directly: replication, PMM, ProxySQL's monitor, Debezium, Liquibase, backups and the DBA.
  - **Why:** without the caps, a burst can reach MySQL's limit. MySQL's "Too many connections" (error 1040) counts as a server failure in ProxySQL, and 5 in one second shun the server, the source included. MySQL's per-user limits (errors 1203 and 1226) don't count.
  - **At its cap,** a node makes the query wait for a free connection, up to `mysql-connect_timeout_server_max` (10 s), then fails it.
  - The numbers come from `mysql_max_connections` (`group_vars/all.yml`) and the number of nodes (`group_vars/proxysql.yml`).
- **The users:** the sportsbook's, with their MySQL passwords, in plain text as in production.
- **The two user rules:**
  - rule 15 (a service reading the member tables, to the source) becomes `sb_app` reading `players`;
  - rule 17 (a consumer whose statements all go to the source) becomes `sb_feed`.
- **Three routing fixes** (production doesn't have them yet):
  - **Rule 10, locking reads to the source:** production's catches only `FOR UPDATE`. `FOR SHARE` and `LOCK IN SHARE MODE` matched `^SELECT` (rule 20) and went to the replicas, where their lock protects nothing.
  - **Rule 11, new: named locks to the source** (`GET_LOCK`, `RELEASE_LOCK`, `RELEASE_ALL_LOCKS`, `IS_FREE_LOCK`, `IS_USED_LOCK`). On the replicas, two sessions could each hold the "same" lock on a different server.
  - **Rule 40, `^CALL get`:** production's `^CALL get*` means "ge" followed by any number of t's, so every procedure starting with "ge" went to the replicas, where a procedure that writes fails (error 1290, read-only).

  To check where a statement went, run it through the load balancer, then on a node:
  ```sql
  SELECT hostgroup, digest_text, count_star FROM stats_mysql_query_digest
  WHERE digest_text REGEXP 'FOR UPDATE|FOR SHARE|LOCK IN SHARE MODE|GET_LOCK|RELEASE_LOCK|^CALL';
  SELECT hostgroup, hostname, errno, count_star, last_error FROM stats_mysql_errors WHERE errno = 1290;
  ```
- **A hung server out of the reads within seconds:** `connect_timeout_server` 2 s, `monitor_ping_interval` 8 s and `monitor_ping_max_failures` 3, where production has 10 s, 200 s and 5 (see the replica that hangs, below).
- **`threads` 2,** one per vCPU of the t3.small. ProxySQL reads it only when it starts, so on a running node a change waits for a restart.
- **`server_version` 8.4.0,** the version ProxySQL tells clients when they connect, since the MySQL servers run 8.4. Some drivers choose features by it.

**Two of the file's settings are off, here as in production.** `set_query_lock_on_hostgroup=true` and `eventslog_default_log=true` are numbers in ProxySQL, not true/false settings, and it reads `true` as 0. So the session lock is off (its default is on), and nothing goes to the query log. The lab keeps production's file as it is until that is decided; `=1` turns them on. The file's other `true` settings are true/false settings and work. To see them on a node:
```sql
SELECT * FROM runtime_global_variables WHERE variable_name IN ('mysql-set_query_lock_on_hostgroup', 'mysql-eventslog_default_log');
```

**Idle connections to MySQL are capped and recycled.** Production added this on 2 December 2026, because idle connections from ProxySQL piled up on the servers. ProxySQL pings its idle connections every 10 s (`ping_interval_server_msec`), so MySQL's `wait_timeout` never closes them.
- **`free_connections_pct`** (production 5, the lab 10): each node keeps at most that percentage of a server's `max_connections` idle, per hostgroup. Production's file sets no `max_connections`, so there it is 5% of ProxySQL's default 1000: 50 idle connections per server and hostgroup, where the default 10% allowed 100, and up to 100 to the source, which is in both hostgroups. The lab has caps (above), so it keeps 10% of them instead: 1 to 5 idle connections per server and hostgroup (10% of 18 to 53). At 5% that would be only 1 or 2.
- **`connection_max_age_ms=1800000`:** a pooled connection older than 30 minutes is closed while no session is using it. In 3.0.2, a connection in regular use is not closed: when it passes the age, ProxySQL resets it, and the reset restarts its age ([#6169](https://github.com/sysown/proxysql/issues/6169), fixed in 3.0.12). So it closes the idle ones, which is what it is here for.

To see the settings and the pool on a node:
```sql
SELECT * FROM runtime_global_variables WHERE variable_name IN ('mysql-free_connections_pct', 'mysql-connection_max_age_ms');
SELECT hostgroup_id, hostname, max_connections FROM runtime_mysql_servers;
SELECT hostgroup, srv_host, status, ConnUsed, ConnFree FROM stats_mysql_connection_pool;
```

**With production's monitor settings, a replica that hangs stays in the reads.** Found on 6 December 2026: the replica's host ran out of memory and stopped answering without going down, and ProxySQL kept it `ONLINE` until the host was rebooted 14 minutes later.
- **Its connections time out instead of failing:** each attempt may take `connect_timeout_server`, 10 s in production's file. That is the whole wait (`connect_timeout_server_max`, 10 s), so the query fails (error 9001) but no attempt does, and `shun_on_failures` (5 failed attempts within one second) never counts one.
- **The replication lag check times out too** (`timeout check`, every 10 s). That is not a replica answering without a lag, so `monitor_slave_lag_when_null` doesn't apply.
- **Missed pings come late:** production's file pings every 200 s (`monitor_ping_interval`) and waits for 5 missed in a row (`monitor_ping_max_failures`), about 17 minutes.
- **It stopped the whole sportsbook, writes included.** Every read waited 10 s and then failed, the workers backed up, and successful transactions fell from 10,000–27,000 to about 200 per 2 minutes. The probe through ProxySQL failed its reads; its writes, to the source, kept working.

**The lab's fix: three settings** (tested on 12 December 2026, below):
- **`connect_timeout_server` 2 s** (ProxySQL's default 1 s, plus 1 s of headroom): an attempt to a hung server fails after 2 s, and the query tries again. With a busy sportsbook, 5 failures in one second shun the server within seconds, and the query's next try goes to the source.
- **`monitor_ping_interval` 8 s and `monitor_ping_max_failures` 3** (ProxySQL's defaults): after 3 missed pings in a row, about 25 s, ProxySQL shuns the server and kills its connections ("missed 3 heartbeats, shunning it and killing all the connections" in its log). That ends the queries stuck on it, and their next try goes to the source. It also catches a hang without traffic.
- **Both are needed.** A shun for failures lasts 10 s (`shun_recovery_time_sec`), then the server is tried again. A shun for missed pings lasts until the server answers a ping again.
- **Coming back:** the first good ping puts the replica back, 4 to 9 s before the lag check takes it out again for its lag. In those seconds, a few reads got data about 4 minutes old.

ProxySQL reads the file on its first start only. After that, a changed file goes in as the company's Jenkins job does it, without a restart: `roles/proxysql/files/reload-from-config.sql`, from the ProxySQL notes in select-star-from-brain. For every module it saves runtime to memory, then runs `LOAD … FROM CONFIG`, memory to disk, disk to memory, and memory to runtime. `LOAD … FROM CONFIG` only adds and replaces rows: a row deleted from the file stays in ProxySQL.

```bash
ansible-playbook proxysql.yml               # install (or upgrade), PMM, Dolphie, config, check, then the sportsbook
ansible-playbook proxysql.yml -t config     # only a changed proxysql.cnf
```

**The install runs on every node at once; the config one node at a time.** After its config, each node must answer a `SELECT` on its own port 3306, through to MySQL, before the next one starts. A node that fails stops the run, and the other two keep serving. ProxySQL is held at its version; changing `proxysql_version` installs the new one everywhere and restarts the nodes one at a time. A restarted node only gets new connections: the application's open connections stay on the other nodes until they reconnect. A config load keeps every connection.

**On a node** (`ssh proxysql-1`):
```bash
sudo mysql                                    # ProxySQL's admin interface (admin, from /root/.my.cnf)
sudo mysql --defaults-group-suffix=_app       # through ProxySQL's port 3306 as sb_probe: where does a statement go?
sudo -i dolphie                               # Dolphie on the admin interface
sudo tail -f /var/lib/proxysql/proxysql.log   # ProxySQL's log
```

**The query log** would write every query as JSON to `/var/lib/proxysql/query.log.NNNNNNNN`, a new file every 1 GB. With `eventslog_default_log` off (above), the file stays empty. Turned on, it wrote about 11 MB a minute per node at the sportsbook's load. Nothing deletes the old files, so the 10 GB disk would be full in about 8 hours.

**Monitoring:**
- **PMM:** each node as a ProxySQL service (`pmm-admin add proxysql`, with the admin login), with PMM's ProxySQL dashboards.
- **Grafana:** ProxySQL's built-in Prometheus metrics (its REST API, `http://<node>:6070/metrics`, no login), read by the `proxysql` job.
  - It has the company's two dashboards, **Lab → ProxySQL Fleet Overview** and **Lab → ProxySQL Host Statistics** (`ansible/grafana-dashboards/`). Their panels and queries are the grafana-dashboards repository's; only the saved datasource and job are the lab's.
  - Host Statistics' three Cluster panels stay empty. Cluster is off, and the metric names those panels use (`pulled_proxysql_servers_total` and two more) aren't among the metrics 3.0.2 exports.
  - Without ProxySQL they are there too, empty.
- **The probe** checks twice: `mysql-source` directly, and `proxysql` through the load balancer. An outage only on `proxysql` is ProxySQL's or the load balancer's.

**The application** connects to `proxysql.lab.internal:3306` while ProxySQL exists, and to `mysql-source` directly otherwise. Liquibase (`sb_migrator`), `dba` and sysbench always connect directly.

**Cost:** about $0.10 per hour more while it runs, plus $0.05 for the replica:
- three t3.small, $0.062;
- the load balancer, about $0.03;
- 30 GB of gp3, under $0.01;
- the DNS zone, $0.50 a month, or nothing if it's deleted within 12 hours.

## Change data capture, on demand

`sportsbook-cdc` on `mysql-pmm` reads the binlog the way Debezium does:
- It logs in as `debezium` and joins `mysql-source` as one more replica, with server ID `184054`.
- It asks for the binlog after the GTIDs it already has, and counts the row changes of `bets`, `bet_selections`, `payments` and `wallet_transactions`.
- There is no Kafka. It keeps its position (the offset, a GTID set) in `/var/lib/sportsbook-cdc/offset.json`, as Kafka Connect keeps it in its offsets topic.

Ansible installs it; nothing starts it.

```bash
sudo systemctl start sportsbook-cdc
journalctl -u sportsbook-cdc -f                # changes per table every 10 s, and how far behind it is
sudo systemctl stop sportsbook-cdc             # the connector is down, as when Kafka Connect is
sudo cat /var/lib/sportsbook-cdc/offset.json   # its position
```

- **The first start** makes a full copy of the four tables, with Debezium's defaults (`snapshot.mode=initial`, `snapshot.locking.mode=minimal`).
  - It takes `FLUSH TABLES WITH READ LOCK` while it reads the binlog position and the tables' structure.
  - Then it reads every row in one `REPEATABLE READ` snapshot.
  - Behind a long-running statement, the lock waits up to 10 s (`snapshot.lock.timeout.ms`), and every write on the server waits with it. Then the copy fails.
- **On the source** it is a `Binlog Dump GTID` thread of `debezium` in `SHOW PROCESSLIST`.
- **Straight to MySQL,** never through ProxySQL, which can't carry a binlog stream.
- **The user** has Debezium's documented privileges, except that `SELECT` is only on the four tables (`schema/sportsbook/changes/0009-cdc-access.sql`). That limits only the full copy: `REPLICATION SLAVE` shows it every change of every table on the server, `players` and `mysql.user` included.

**The drill: a lost position.** A PostgreSQL replication slot holds the WAL until its connector comes back. MySQL keeps binlogs for `binlog_expire_logs_seconds` (3 days here), whether a stopped reader still needs them or not.
1. Start the connector, let it run a minute, and stop it.
2. Let the retention pass, in a minute instead of 3 days. As `dba` on `mysql-pmm`:
   ```sql
   SET GLOBAL binlog_expire_logs_seconds = 60;
   FLUSH BINARY LOGS;   -- closes the current binlog, the one with the connector's position
   -- a minute later:
   FLUSH BINARY LOGS;   -- at the rotation, MySQL deletes the binlogs older than the retention
   SET GLOBAL binlog_expire_logs_seconds = 259200;
   ```
   To check whether it can resume, with the `gtids` from its offset:
   ```sql
   SELECT GTID_SUBSET(@@GLOBAL.gtid_purged, '<gtids>') AS resumable,   -- 1: yes, 0: the position is lost
          GTID_SUBTRACT(@@GLOBAL.gtid_purged, '<gtids>') AS lost;      -- the transactions it will never read
   ```
3. Start it again. It fails with the error a replica gets: `Cannot replicate because the source purged required binary logs ... the missing transactions are '...'`. The service stays failed. Debezium fails the same way.
4. Recover: `sudo rm /var/lib/sportsbook-cdc/offset.json`, and start it. It makes a new full copy, then reads the binlog. Debezium does the same with `snapshot.mode=when_needed`, or after its offsets are deleted.
   - The consumers get the tables' current rows, not the changes they missed.
   - A row deleted in between never gets a delete event.

With a replica running, check first that it is caught up: a stopped replica loses its position the same way. To keep the binlogs in S3, run the binlog backup script before step 2. Debezium can't read them from there.

## Destroy

```bash
cd labs/mysql-single/terraform
terraform destroy
```

It also deletes the backup bucket with everything in it, and removes the SSH config and the inventory. The lab's secrets are deleted at once, without Secrets Manager's recovery window, so the next deploy can create them again; the backups they encrypted are gone with the bucket.

## Tested

The first deploy (23 October 2026, Percona Server 8.4.11-11 on a t3.medium) checked:
- **XtraBackup 8.4.0-7** backs up the newer server as the `backup` user: a full backup in 14 seconds, under load. Prepare and restore are yours to practise.
- **The sportsbook's migrations and data:** all 47 changesets, about 1 GB.
- **The sportsbook application,** over a full match cycle:
  - 80 requests a second plus the kick-off surges, 99.99% of them under 0.5 s;
  - no deadlocks, lock timeouts or connection errors;
  - matches kick off, score, finish and are settled;
  - every batch job and the regulatory report run, and every player's wallet agrees with the ledger.
- **Running the playbook again** changes nothing on the MySQL server.

The deploy of 29 October 2026, from scratch, checked:
- **MySQL's first start** creates the data directory with the password policy already in `lab.cnf`.
- **The sportsbook's data** in about 5 minutes, all 47 changesets.
- **The AWS backup scripts**, run as root from `/opt/scripts`:
  - an XtraBackup full backup to S3 in 20 seconds, the same size in S3 as on `/backup`;
  - a refused upload (a folder the IAM role may not write to) reported as a failed transfer;
  - a binlog chain from `mysql-bin.000001`: 19 binlogs in 27 seconds, each the same size in S3 as on the server;
  - an upload over an existing binlog refused (`PreconditionFailed`) and the object left unchanged;
  - the metrics of both scripts in Prometheus (`node_mysql_*`, `instance="mysql-source"`).
- **The backup encryption key** in Secrets Manager: readable by the server's IAM role, not in Terraform's state.

The deploy of 8 November 2026, from scratch, checked the audit log (Percona Server 8.4.11-11):
- **The component and its settings:** installed by Percona's script (`/usr/share/percona-server/audit_log_filter_linux_install.sql`); after the restart every setting from `lab.cnf` is in effect, with no warnings. SELinux is enforcing, with no denials.
- **The filter `ddl_dcl_only`, assigned to every account:** in a test session, all 11 DDL and DCL statements were logged with the account and its host. INSERT, UPDATE, DELETE and SELECT were not. Passwords in `CREATE USER` and `ALTER USER` show as `<secret>`, never as plain text.
- **The lab's own setup is in the log:** the playbook's users, roles and grants, and the migrations' tables and grants (`sb_migrator` from the PMM server).
- **Running the playbook again** changes nothing, and the filter keeps its first revision.

The deploy of 20 November 2026 checked the denied statements (Percona Server 8.4.11-12), with a test account that may read one column of one table:
- **Logged, with the account, its IP and the error code:**
  - `SELECT`, `UPDATE`, `INSERT`, `DELETE`, `DROP TABLE`, `SET GLOBAL`, `CALL` and `PREPARE`, over TCP and over the socket, each with its text;
  - a denied `USE` (the client sends it as its own command, Init DB) and denied server-side prepared statements (mysql-connector-python's Prepare command), without a text: the component doesn't write one for those commands.
- **Passwords:** denied `CREATE USER`, `ALTER USER` and `SET PASSWORD` show `<secret>`. The test passwords are nowhere in the log.
- **Not logged:** the account's allowed `SELECT`, also as a prepared statement; a syntax error, a duplicate key and a missing table; root's DML; and the sportsbook's 78,385 statements in 60 seconds.
- **Updating the filter:** a rerun on a lab with the old filter changed only the filter. The next rerun changed nothing.

A second deploy on 8 November 2026 checked the replica:
- **Without a replica,** a deploy is unchanged: the playbook took 766 s (763 s before), and the replica's plays ended at once.
- **Adding it:**
  - `terraform apply -var mysql_replica=true` took 51 s and added only the replica's server and disks.
  - `site.yml` took 366 s, setting up the replica included.
  - The bucket was empty, so the backup script took a full backup (23 s, 303 MB). The restore took 26 s and the catch-up 12 s.
- **The replica:**
  - `server_id = 2`, read-only (a write as root was refused), and a new `server_uuid`.
  - It replicates with GTIDs, 0 s behind, with no transactions of its own.
  - It is in PMM, and Prometheus found it by itself.
- **TLS:** the replication connection uses TLS 1.3. Without TLS (`SOURCE_SSL = 0`), the source refused `repl` (`Access denied`, error 1045).
- **Running the playbook again** changed nothing on the three servers.
- **Removing it** (a plain `terraform apply`) destroyed only the replica's 6 resources. `mysql-source` kept running, with no restart, and kept serving the sportsbook.

The deploy of 9 November 2026 checked the availability probe and the dashboard, on Grafana 13.3.0:
- **Prometheus** scrapes the sportsbook's workload and probe (both targets up).
- **Lab: Sportsbook** is in Grafana's folder "Lab", and every panel's query returns data.
- **The probe:**
  - 8 seconds of `super_read_only` were measured as an 8.027 s write outage (error 1290), while reads went on.
  - A MySQL restart was measured as 11.411 s (error 1053).
  - Both are in `sportsbook outages`, the journal and the metrics, and on the dashboard as red time ranges with their error.
- **The heartbeat table** was created once: one `CREATE TABLE` in the audit log, also after the restart's reconnect.
- **Annotations:** kick-offs, settlement and withdrawals are marked too.
- **Running the playbook again** changes nothing.

The deploy of 12 November 2026 checked the slow queries in PMM:
- **The dashboard** is in PMM's folder "Lab", and its data sources are this PMM's Metrics and ClickHouse.
- **The custom query** on `mysql-source`:
  - Two SELECTs run as `dba` (`SLEEP(150)` and `SLEEP(270)`) appeared after 60 s, with their ID, user, host, state and text.
  - The sportsbook's slow UPDATEs and INSERTs during its data load appeared too.
- **The panels:**
  - With one service selected, every panel had data. The Query Analytics panel listed the finished `SLEEP(150)`: 150 s on average, over its 120 s limit.
  - With *All*, the Query Analytics panel failed and *Slow Queries By User* showed nothing (the known problems above).
- **A changed query file** is picked up without a restart: with the SELECT limit lowered to 5 s on the server, a 40 s SELECT appeared at 24 s.
- **Running the playbook again** put back the dashboard edited in PMM and the changed query file. The run after it changed nothing.

The deploy of 29 November 2026, with the replica (Terraform 153 s, playbook 967 s), checked version 2 of the slow queries. Each incident was played by the user who causes it in production, from the PMM server:
- **Installed next to production's:** a rerun installed only the version 2 file on both servers and the version 2 dashboard. PMM ran the queries without a restart or an error.
- **A forgotten transaction:** `sb_support` updated a player and stayed idle. The application's `UPDATE` of that player (DML) and `SELECT … FOR UPDATE` (DQL, `LOCKING=yes`) appeared after 5 s, and their lock waits named the support session, idle in its transaction, with its last statement.
- **An ALTER behind a snapshot:** `sb_migrator`'s `ALTER TABLE promotions` waited behind an open `sb_reporting` snapshot (DDL, a metadata wait naming the snapshot), with the application's SELECT queued behind it.
- **A pile-up through a foreign key:** when the snapshot ended, the ALTER waited on `player_promotions` instead. The forgotten transaction held its metadata lock through the foreign key to `players`. For 20 s, 33 of the application's `UPDATE players` queued behind the ALTER, and each of their waits named the forgotten transaction as the blocker.
- **Reports:** `sb_reporting`'s 310 s SELECT appeared after 300 s; its 100 s one did not. An `INSERT … SELECT` was DML.
- **Prepared statements and procedures:** an `UPDATE` sent over the binary protocol, as Java and Go drivers send it, was DML after 5 s. Binary and SQL `EXECUTE` SELECTs were DQL, with their own text. A `CALL` counted once.
- **The replica:** a 70 s SELECT appeared after 60 s; replication's own threads never did.
- **Query Analytics:** a statement's digest is QAN's query ID, so the dashboard's links open the right query.
- **The dashboard** showed each incident live. The time range kept each statement and wait with the longest time it was seen.

The same day, a second deploy load-tested the low-risk version of the queries against the first one (which read `data_locks` and `INNODB_TRX`), during an incident: a batch transaction holding 1,013,700 row locks, and the sportsbook's forgotten-transaction waits.
- **Normal operation:** both queries about 4 ms. EXPLAIN ANALYZE showed InnoDB's lock tables never read.
- **During the incident:** the lock-waits query took 52 ms, against 106–149 ms for the first version. The slow-statements query took 5 ms.
- **sysbench** (32 threads, 300 transactions per second), in alternating 40 s windows with no monitoring, the new queries every second, or the first version every second (ten times PMM's rate): no measurable difference. The 99th percentile was 121–298 ms in every case.
- **PMM** collected both metrics without an error. The blocker's transaction age came from `events_transactions_current`, up to 299 s.

The deploy of 30 November 2026, with the replica and ProxySQL, took 19 min 32 s (Terraform 199 s, playbook 973 s) and checked ProxySQL 3.0.2:
- **The file against runtime:** 36 of the file's 38 settings are in effect. `set_query_lock_on_hostgroup` and `eventslog_default_log` are 0 (see *ProxySQL, on demand*).
- **Reads and writes:**
  - The sportsbook's reads went to the replica and the source about 10 to 1, as the weights say.
  - Its transactions, writes and `SELECT … FOR UPDATE` went to the source, and so did every `sb_feed` statement (rule 17).
  - Rule 30 (`^\(SELECT`) loads as written.
- **The users:** all six log in through ProxySQL, including `sb_reporting` (caching_sha2_password, without TLS).
- **The replica:**
  - `STOP REPLICA`: all three nodes took it out of the reads within 18 s, and put it back within 19 s of `START REPLICA`.
  - 30 s behind (`SOURCE_DELAY = 30`): out at the first check over 15 s, back within 19 s after.
  - The application had no errors in either.
- **A node down** (`systemctl stop proxysql` on `proxysql-2`):
  - Its clients reconnected to the other two within 2 s. The probe through ProxySQL measured a 0.273 s write outage.
  - The regulatory report running on that node failed.
  - The load balancer marked the node unhealthy within 15 s. Until then, one new connection to it was refused.
  - Started again, it was healthy within 15 s, but it still had no clients a minute later.
- **A bad change** (a typo in `sb_probe`'s password, and `sb_support` removed from the file):
  - `proxysql-1` loaded it and failed its check after 30 s (`Access denied` from MySQL), and the run stopped there.
  - `proxysql-2` and `-3` were not touched. `sb_support` was still in `proxysql-1`'s runtime.
  - The next run, with the right file, repaired `proxysql-1` in 40 s.
- **The two settings turned on, on one node** (at runtime only):
  - The session lock gave no locked sessions and no error 9006. ProxySQL parses the sportsbook's `SET SESSION innodb_lock_wait_timeout = ?, max_execution_time = ?`.
  - The query log wrote about 11 MB a minute.
- **Monitoring:**
  - Each node is in PMM as a ProxySQL service, and the three `proxysql` targets are up in Prometheus.
  - Two metric names in Host Statistics had typos. They are fixed here and in the grafana-dashboards repository.

The deploy of 6 December 2026, with the replica and ProxySQL (Percona Server 8.4.13-13, Terraform 196 s), checked what 2 and 3 December added. Its time isn't comparable: an old SSH host key on the machine running Ansible stopped the first run at the ProxySQL nodes, and the second run configured them in 371 s.
- **The PMM admin password** passed PMM's password policy, on this lab's first deploy since the fix of 26 November. The second run changed nothing on the MySQL servers or the PMM server.
- **Change data capture,** under the sportsbook's load:
  - The first start copied the four tables (4.3 million rows) in 51 s, with the global read lock held 0.01 s. Then it read the binlog 0 s behind the source, as a `Binlog Dump GTID` thread of `debezium`.
  - Stopped and started again, it resumed from its offset.
  - **The lost position:** two `FLUSH BINARY LOGS` 65 s apart purged three binlogs, and the check said `resumable` 0. The start failed with the replica's error, and the service stayed failed. The replica, caught up, wasn't affected.
  - Without the offset: a new full copy, then the binlog.
  - **Behind a 15 s `SELECT` on `bets`:** the full copy's `FLUSH TABLES WITH READ LOCK` waited for the table, and every write of the sportsbook waited for the global read lock behind it. After 10 s the copy failed (1205). The probe measured a 9.8 s write outage on `mysql-source`.
- **ProxySQL's idle connection limits:**
  - 140 connections at once through `proxysql-1`, as a test user without a connection limit (in that node's runtime only): 131 went to the replica, and no client got an error.
  - Then 73 idle, and 50 from 20 s on: 5% of 1000. On the replica, 48 of them were idle connections from `proxysql-1`.
  - 30 minutes after the burst (`connection_max_age_ms`), within 20 s, the 50 idle connections to the replica became 2, and no connection of the test user was left on either server. The sportsbook's connections from `proxysql-1` to the source, in use all the time, kept their IDs for at least 34 minutes, as #6169 describes for 3.0.2. ProxySQL's count of resets rose slowly, from 5 to 15.
- **Production's replica query:** an `sb_app` `SELECT` showed after 183 s (limit 180 s), and an `sb_reporting` one after 1003 s (limit 1000 s). Version 2 showed them after 63 s and 303 s (limits 60 s and 300 s).
- **A replica that hangs** (by accident, see [ProxySQL](#proxysql-on-demand)): a second MySQL loading a whole dump on the replica's host ran the t3.medium out of memory. The host stopped answering for 14 minutes, until a reboot; ProxySQL kept it in the reads. Replication was back 0 s behind a minute after the reboot.
- **The MySQL Shell backup** (`mysql_backup_v3_aws.sh --mysql_shell`), on a real server for the first time: a 78 MB encrypted archive (`.tar.xbcrypt`) in S3.
  - `mysql_restore_v2_aws.sh` streamed, decrypted and unpacked it in 6 s.
  - `util.loadDump` loaded `sportsbook.payments` from it into a second, empty MySQL on the replica's host: 172,239 rows, the newest at the dump's time, 0 warnings. It ran under `systemd-run --scope -p MemoryMax=700M`, after the first try without a cap hung the host. Load a dump on another server.
  - `xbcrypt` with an empty key file fails without writing anything; it aborts with a core dump.
- **The backups dashboard's fix for a server's first backup** (dba-ops-scripts, 6 December), with MySQL backups detail imported by hand into Grafana 13.3.0. The source's first full, incremental and MySQL Shell backup were each drawn once, where the old queries drew none. The second full and incremental backups were drawn once each by both.

The deploy of 12 December 2026, with the replica and ProxySQL (Terraform 206 s, the playbook 993 s: 19 min 59 s), checked what 12 December added. The tests ran through a node's own port, as a test user without a connection limit, added to that node's runtime only.
- **ProxySQL's connection caps** (35, 18 and 53, on every node), on `proxysql-1`:
  - 80 reads of 15 s at once: 53 ran on the replica and 18 on the source. The other 9 waited 10 s and failed at ProxySQL (error 9001, `Max connect timeout reached while reaching hostgroup 2`).
  - 45 writes of 15 s at once: hostgroup 1 stopped at 35, the sportsbook's 7 connections included, so 28 ran. The other 17 failed with error 9001 after 10 s. The cap is shared by all users.
  - MySQL peaked at 78 connections on the replica and 75 on the source (`max_connections` 200), and refused none. Both servers stayed `ONLINE`.
- **The routing fixes (rules 10, 11, 40)** on `proxysql-1`, and production's rules on `proxysql-2` (in its runtime only, then loaded back from its disk):

  | Statement | Production's rules | The fixes |
  |---|---|---|
  | `FOR UPDATE` | source | source |
  | `FOR SHARE`, `LOCK IN SHARE MODE` | replica | source |
  | `GET_LOCK`, `RELEASE_LOCK` | replica | source |
  | `CALL get_value()` (reads) | replica | replica |
  | `CALL generate_value()` (writes) | replica: error 1290 | source |

  Two sessions asking for the same named lock: the second always got 0, with both. With production's rules, both sessions happened to land on the only replica. With two replicas, each can get the lock on a different one.
- **Not fixed by the rules, the same with both:**
  - `SELECT ROW_COUNT()` after an `UPDATE` is a read, so it went to the reads and answered 0, not 1. The affected rows the client gets back from the `UPDATE` itself are right.
  - A user variable set by a read (`SELECT v INTO @x`) exists only on the server that ran it. The `INSERT` that used it ran on the source, where `@x` was NULL (error 1048).
  - `LAST_INSERT_ID()` was right: ProxySQL sent it to the source, where the `INSERT` ran, whatever the rules say.
  - A read right after a write can miss it: once, `MAX(id)` on the replica was one row behind.
- **A replica that hangs:** MySQL on the replica frozen with `kill -STOP` for 5 minutes, and one read a second through each node (about 300 a node). A `systemd-run` timer sent `kill -CONT`.
  - First with different settings on each node, in their runtime only:

    | Node | Settings | Out of the reads | Failed reads |
    |---|---|---|---|
    | `proxysql-2` | production's | never, in the 5 minutes | 267, each after 10 s (error 9001) |
    | `proxysql-3` | pings every 8 s, 3 missed | after 26 s, for missed pings | 22, all in the first 30 s |
    | `proxysql-1` | the same, and `connect_timeout_server` 2 s | after 4 s, for failures; then for missed pings | 0 |

  - Then the three settings on every node, from the playbook (`proxysql.yml -t config`, 46 s): each node took the replica out 3 s after the freeze, and for good after one or two 10 s retries. 1 read failed out of about 900: it was running on the replica when MySQL froze, and still waiting at the probe's limit of 30 s. Others caught there took 26 to 28 s, then got their answer.
  - The sportsbook kept up with its target rate both times. Its failed reads in the 10 minutes around the freeze: about 460 with `proxysql-2` on production's settings (its share of the traffic), 3 with the fix on every node. Lock timeouts, as in any 10 minutes, aren't counted.
  - After the freeze, the replica was back in the reads within a minute, after the short return and the shun for its lag (218 to 241 s behind) described above.

The deploy of 25 December 2026, from scratch with the replica (Terraform 141 s, playbook 858 s: 16 min 39 s), checked `vm_config_v3.sh` and the swap file (Percona Server 8.4.13-13):
- **The script's report** passes on both database servers, with the huge pages as its only open point. SELinux enforcing, without a denial.
- **jemalloc** is in use: over a million small allocations in `performance_schema.malloc_stats`, and no heap from the C library.
- **Percona's telemetry** is off, the agent too.
- **All three servers rebooted at once:** back in 30 to 36 s. Swap, disk settings and the kernel's settings were in place, Transparent Huge Pages are off from the boot on, and the applications continued. The replica was up before the source and reconnected at its next try, 60 s later.
- **Running the playbook again** changes nothing (305 s, with the replica).
- **Docker without a new kernel** installs in 41 s (176 s before), and PMM, Prometheus and Grafana start again after a reboot.

Not tested yet:
- **sysbench over TLS** (on demand): its login with MySQL 8.4's default authentication.
- **ProxySQL's `threads` 2 and `server_version` 8.4.0:** all the sportsbook's users still log in through ProxySQL, and 2 threads carry its kick-off surges. The file was only parsed offline.
