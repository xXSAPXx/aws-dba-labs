# Lab: postgresql-single

A single PostgreSQL 17 server (PGDG packages) in a private subnet, monitored by PMM 3, with Prometheus and Grafana next to it for the lab's own dashboards. Use it to practise configuration, query analysis with pg_stat_monitor and PMM, and the basics before the HA labs. pgBackRest archives the WAL to an S3 bucket, ready for backups; pg_repack is installed.

## What it deploys

- **VPC** `10.0.0.0/24`: one public subnet, two private subnets in two availability zones, and a NAT gateway.
- **postgresql-source**: PostgreSQL 17 (PGDG packages) with pg_stat_monitor, pgAudit and data checksums, in private subnet 1. Its data lives on a separate encrypted gp3 volume (20 GB by default, mounted at `/var/lib/pgsql`), and the logical backups on another (20 GB, `/backup`). The configuration is sized from the server's RAM and CPUs (`conf.d/01-lab.conf`, every setting commented), and `pg_hba.conf` lets each user reach only its own database, only from the PMM server. TLS is on, with a certificate signed by the [lab CA](#tls-the-lab-ca).
- **postgresql-replica**, only when you ask for it: a streaming replica of `postgresql-source`, built from the latest backup. See [A replica, on demand](#a-replica-on-demand).
- **pmm-server**: PMM 3 (Docker) in the public subnet, with [Prometheus and Grafana](#prometheus-and-grafana) next to it (Docker). Also the SSH jump host and the application side: the labapp probe and shop workload, and the load tools (psql, pgbench). SSH, the PMM UI, Grafana and Prometheus accept connections only from your `admin_cidr`.
- **Backup bucket** for pgBackRest and the pg_dump backups, destroyed with the lab, an IAM role for `postgresql-source` to use it, and the repository's passphrase in Secrets Manager. The playbook sets up pgBackRest (encrypted), WAL archiving, the backup script and the WAL archiving monitor with their cron and their dashboard: see [Backups: pgBackRest and the S3 bucket](#backups-pgbackrest-and-the-s3-bucket).

Both servers run Rocky Linux 10 (the newest official image at deploy time): PostgreSQL on a t3.small, the PMM server on a t3.medium because it also generates the load. Change them with `postgresql_instance_type` and `pmm_instance_type` in `terraform.tfvars`; Rocky Linux 10 needs a current type such as t3 or m7i, not t2.

t3 instances are burstable: each may use 20% of its vCPUs continuously and more in bursts, paid for with CPU credits, and a new one starts with none. The lab runs them in `unlimited` mode, so they are never throttled and CPU above the 20% is billed instead. With `cpu_credits = "standard"` in `terraform.tfvars` the price is fixed, but a server without credits is throttled, which looks like a slow database or a slow application in PMM. For heavy load tests, use a non-burstable type for PostgreSQL such as `m7i.large`.

**Cost:** about $0.12 per hour in us-east-1 while the lab runs (NAT gateway $0.045, t3.medium $0.042, t3.small $0.021, two public IPs $0.010, 70 GB of gp3 disks $0.008, the passphrase secret $0.001). CPU above the t3 baseline adds about a cent per hour with the default workload, and at most $0.16 per hour if both servers run flat out. Backups in the S3 bucket cost $0.023 per GB-month: cents for a lab session. The replica, while it exists, adds about $0.03 per hour (a t3.small and 50 GB of gp3). Always run `terraform destroy` when you're done.

Terraform (`terraform/`) builds the infrastructure. Ansible (`ansible/`) installs and configures everything on the servers; [how the Ansible part works](../../ansible/README.md).

## Before your first deploy

Run all commands from a Linux or macOS shell. On Windows, use Ubuntu on WSL (see the [root README](../../README.md#before-your-first-lab)).

1. Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` and set `aws_key_pair`, `admin_cidr` and `ssh_private_key_path`.
2. Add this line at the top of `~/.ssh/config`:
   ```
   Include aws-postgresql-lab.conf
   ```
3. Install the Ansible collections the lab needs (once, and after they change):
   ```bash
   ansible-galaxy collection install -r labs/postgresql-single/ansible/requirements.yml
   ```
4. Clone [dba-ops-scripts](https://github.com/xXSAPXx/dba-ops-scripts) next to this repository (`dba-ops-scripts/` beside `aws-dba-labs/`): the playbook takes the VM configuration script, the PostgreSQL backup script and the WAL monitor from there (`dba_ops_scripts_dir` in `ansible/group_vars/all.yml`).

## Deploy

```bash
cd labs/postgresql-single/terraform
terraform init
terraform apply              # about 2.5 minutes

cd ../ansible
ansible-playbook site.yml    # about 17 minutes on the first run with the replica, 5 after that
```

`terraform apply` also writes the SSH config (`~/.ssh/aws-postgresql-lab.conf`) and the Ansible inventory (`ansible/inventory.ini`) with the new IPs, the disks, the backup bucket and the passphrase's secret. The playbook sets up the PostgreSQL server's VM with [`vm_config_v3.sh`](../../ansible/README.md#the-database-servers-vm-a-script-not-ansible) from dba-ops-scripts (and checks it at the end), installs PostgreSQL (with TLS, its certificate signed by the lab CA) and PMM, sets up pgBackRest (encrypted) with WAL archiving to the bucket, the backup script and the WAL archiving monitor with their cron, generates the lab passwords into `ansible/credentials/`, registers PostgreSQL in PMM, builds the shop database with Liquibase (the first run also generates its data, about 5 minutes), and starts the application: the labapp probe and the shop workload. Last, it takes the first full backup (about a minute).

The two servers are set up at the same time, and the shop's data is generated while PMM is still being installed: the long steps overlap. If the new NAT gateway is slow to pass traffic, the first run takes a minute or two longer.

## Connect

```bash
ssh pmm-server               # PMM server / jump host
ssh postgresql-source        # PostgreSQL, through the jump host
ssh postgresql-replica       # the replica, while it exists
```

The PMM server only relays the connection (ProxyJump), so your private key never leaves your machine.

Database logins: on `postgresql-source`, `sudo -u postgres psql`; over the network from the PMM server, your admin user `dba` (password in `~/.pgpass`, also in `ansible/credentials/postgresql_dba_password`):

```bash
ssh pmm-server
psql -h postgresql-source -U dba postgres
```

PMM UI: the `pmm_url` from `terraform output`. Log in as `admin` with the password from `ansible/credentials/pmm_admin_password`.

### Prometheus and Grafana

Next to PMM on `pmm-server`, in Docker (one Compose project in `/opt/prometheus-grafana`): the lab's own dashboards, and the stack the PostgreSQL backup scripts will report to, through node_exporter on `postgresql-source`. PMM keeps its own metrics and dashboards: Query Analytics, PostgreSQL's metrics, and the [lock blocking](#locks-who-blocks-whom) custom queries.

| | URL (`terraform output`) | Login |
|---|---|---|
| Grafana 13.3 | `grafana_url`: `http://<pmm public IP>:3000` | `admin`, password in `ansible/credentials/grafana_admin_password` |
| Prometheus 3.15 | `prometheus_url`: `http://<pmm public IP>:9090` | none; only your IP reaches it |

- **Prometheus** scrapes every 15 s and keeps 1 day: itself, Grafana, node_exporter (job `node`), and labapp's probe and workload on `pmm-server` (jobs `labapp-probe` and `labapp-workload`). No alert rules yet.
- **The lab's servers** are found through the EC2 API by their `Lab` tag (EC2 service discovery): no IP in the configuration. The `node` job takes every server found except the PMM server, which runs no node_exporter, and labels each with its EC2 `Name` (`instance="postgresql-source"`). The PMM server's IAM role (`postgresql-single-monitoring`) may only list the instances.
- **node_exporter** on `postgresql-source` (EPEL package `node-exporter`, port 9100): the server's CPU, memory, disks and network, and every `*.prom` file in `/var/lib/node_exporter/textfile_collector`, where backup scripts write their metrics.
- **Grafana** has Prometheus as its data source, and two dashboards in the folder "Lab":
  - **Lab: Application** ([the shop workload](#the-shop-workload), [downtime](#measure-downtime)). labapp marks outages, flash sales, batch jobs and scenarios on it.
  - **PostgreSQL backups detail** ([the backups and WAL archiving](#the-backups-dashboard)).

  The lab's dashboards come from files (`prometheus_grafana_dashboards`); edits in Grafana are kept until the file changes.
- On the server: `docker logs prometheus`, `docker logs grafana`. Changes to the configuration belong in the role (`ansible/roles/prometheus_grafana`): the playbook overwrites them, checks `prometheus.yml` with `promtool` and restarts what changed.

## The shop database

The lab's application database: an online shop with 28 tables, about 40 foreign keys, hot rows and big tables, about 1.6 GB of generated data, and [exercises](../../schema/shop/README.md#exercises-the-built-in-flaws): six production flaws and six slow queries to find and fix. It's built and changed only through Liquibase migrations: see [schema/shop](../../schema/shop/README.md).

To change the schema, add a migration file to `schema/shop/changes/` and apply only the migrations (seconds, everything else keeps running):

```bash
cd labs/postgresql-single/ansible
ansible-playbook migrate.yml
```

On the PMM server, `liquibase-shop status`, `update-sql`, `history` and `rollback-count` run Liquibase directly. The shop users log in from there too (passwords in `~/.pgpass`):

```bash
psql -h postgresql-source -U shop_app shop         # the application: DML only, 5 s statement timeout
psql -h postgresql-source -U shop_reporting shop   # reports: read-only
```

## The shop workload

From the end of the playbook, the [labapp workload](../../tools/labapp/README.md#the-workload) on the PMM server runs the shop's traffic against the `shop` database, like a production application: about 100 requests per second of browsing, carts, checkouts, payments and shipping, rising and falling in an hourly cycle, with a flash sale every 30 minutes. Long-running reports (30 s, 1 min and 5 min) and batch jobs (cart cleanup, restock, a stock recount that locks every stock row for 90 s) run on schedules that fit a 1–2 hour lab.

Watch it on the **Lab → Lab: Application** dashboard in Grafana: throughput against the target rate, response times, errors by kind (lock timeouts, cancels, deadlocks, connection errors), and when each report and batch job ran. Control it from the PMM server:

```bash
ssh pmm-server
labapp load status              # rates, mode, queued requests, running jobs
labapp load rate 60             # more traffic
labapp load flash-sale 300      # a 5-minute flash sale, now
labapp load checkout-in-db 100  # every checkout through the database function shop.place_order()
labapp load back-office on      # start the slow queries of the tuning exercises (off: stop them)
labapp load run stock_recount   # a batch job, now
labapp load pause               # quiet, e.g. to look at one query in isolation
labapp load resume
```

Every change you make to the shop database, from a migration to a restart or a killed session, shows up there as the application sees it.

For a drill, start an incident yourself. A [scenario](../../tools/labapp/README.md#scenarios-incidents-on-demand) plays a person or a tool making a production mistake, says which protection it switches off, and ends by itself:

```bash
labapp scenario list                          # what each one does and what it switches off
labapp scenario run forgotten-transaction     # a support engineer leaves a transaction open
labapp scenario run migration-behind-report   # an ALTER TABLE waits behind a long report, with SET lock_timeout = 0
labapp scenario run revoked-privilege         # a security cleanup revokes SELECT on orders from the application
labapp scenario run abandoned-slot            # a replication slot nobody reads holds the WAL
labapp scenario run dropped-table --confirm orders   # DROP TABLE shop.orders: it stays dropped
labapp scenario run similar-products          # the shop launches vector search: "similar products" on every page
labapp scenario stop                          # end them now
```

## More load: pgbench

The PMM server acts as the application: it sends load to PostgreSQL over the network, like an application server would. `psql` and `pgbench` are installed there, and the `bench` user's password is in `~/.pgpass` (for `rocky` and `root`) for every PostgreSQL server of the lab, so you only name the server:

```bash
ssh pmm-server
pgbench -h postgresql-source -U bench -i -s 20 bench               # create ~300 MB of test data (once)
pgbench -h postgresql-source -U bench -c 8 -j 2 -T 300 -P 10 bench # 8 clients for 5 minutes, progress every 10 s
psql -h postgresql-source -U bench bench                           # SQL shell as the bench user
```

Watch the effect in PMM: **Dashboards → PostgreSQL → PostgreSQL Instance Summary**, and **Query Analytics**.

For a live view on the database server itself, two tools are installed. Run them as the `postgres` OS user:

```bash
ssh postgresql-source
sudo -iu postgres pg_activity    # overview
sudo -iu postgres pg_top         # drill down into one PID
```

- **[pg_activity](https://github.com/dalibo/pg_activity)**: all sessions with their queries, waits and per-process CPU / memory / IO. `F1` / `F2` / `F3` show running / waiting / blocking queries; select a process with the arrow keys and press `C` to cancel or `K` to terminate it. `h` lists all keys.
- **[pg_top](https://pg_top.gitlab.io/)**: press a key, then enter a PID. `Q` shows its full query, `E` its EXPLAIN plan, `L` the locks it holds. `A` runs EXPLAIN ANALYZE, which **executes the statement again**, so never use it on an UPDATE or DELETE.

### A report from the server log: pgBadger

[pgBadger](https://github.com/darold/pgbadger) is installed on the database server for when you need it. It turns PostgreSQL's log into one HTML report: the slowest and most frequent slow statements (over 500 ms), lock waits, errors, temporary files, checkpoints and autovacuum runs. It only reads the log files, so it costs the database nothing. Nothing runs on a schedule.

```bash
ssh postgresql-source
sudo -iu postgres bash -c 'pgbadger --prefix "%m [%p] %q%u@%d app=%a client=%h " -f stderr --outdir /tmp -o pgbadger.html /var/lib/pgsql/17/data/log/postgresql-*.log'
```

- `--prefix` must match the server's `log_line_prefix` exactly, or pgBadger finds nothing in the log.
- The command runs through `bash -c` as `postgres`, because only that user can read the log directory and expand the `*`.
- For a report you can read in the terminal, use `-o pgbadger.txt`.

The report is one self-contained file. Copy it to your machine and open it in a browser:

```bash
scp postgresql-source:/tmp/pgbadger.html .
```

For locks, look at **Locks → Most frequent waiting queries** and **Events → Most frequent errors/events**. The waiting-queries ranking only counts waits that ended by getting the lock; waits cancelled by a lock timeout are under Events. The log holds one file per weekday, so a report covers at most the last seven days.

## Measure downtime

While the lab runs, the [labapp probe](../../tools/labapp/README.md) on the PMM server writes to PostgreSQL four times a second, like an application would. Whatever you do to the database, it measures what the application experiences: every outage with its exact start, end and duration, and the write and connect latency.

- **In Grafana:** the **Lab → Lab: Application** dashboard shows UP / DOWN, the ongoing outage, outages and downtime in the selected time range, and latency, next to the shop workload. Outages are marked on it in red.
- **On the PMM server:** `labapp outages` lists every outage measured:
  ```bash
  ssh pmm-server
  labapp outages
  ```

Try it: `ssh postgresql-source`, run `sudo systemctl restart postgresql-17`, then check `labapp outages`. A restart costs the application about a second of write downtime.

## Locks: who blocks whom

PostgreSQL keeps no history of lock waits, and PMM has no view of them for PostgreSQL: Query Analytics has no lock time, and the dashboards only count locks by type. What the server gives you:

| Where | Shows | History |
|---|---|---|
| pg_activity (`F2` waiting, `F3` blocking), or `pg_stat_activity` with `pg_blocking_pids()` | Blocker and waiting sessions, with their statements | Live only |
| The server log, `/var/lib/pgsql/17/data/log/` (`log_lock_waits`), raw or as a [pgBadger report](#a-report-from-the-server-log-pgbadger) | Every wait longer than 1 s: the waiting statement, the table, the blocker's process ID | Yes. Find the blocker with `sudo grep '\[<pid>\]'` in the same log; it's only there if one of its statements took longer than 500 ms |

The lab adds the missing piece to PMM: the **Lab → PostgreSQL lock blocking** dashboard. Custom queries of the PMM client sample `pg_stat_activity` every 5 seconds and record the sessions at the **root** of lock waits, so PMM keeps the history:

- **Who blocks:** sessions blocked over time by blocking user and by application, and which user caused the most waiting in the selected time range. Click a user to filter the dashboard to it.
- **What they run:** the blocking statements of the selected users, with the most sessions each blocked and how long its transaction was open.
- **Who waits:** the users and applications being held up.

It is in PMM, in the folder Lab: its metrics come from PMM's own custom queries, so it stays there, while **Lab: Application** is in the lab's Grafana. Look at it after you have tried an exercise yourself: it names the culprit.

How to read it, and how to install the same in another PMM: [PostgreSQL lock blocking](../../ansible/roles/pmm_client/README.md). Switch it off with `pmm_client_lock_blocking_enabled: false`.

## pgwatch, next to PMM: a try-out

[pgwatch](https://pgwat.ch) is CYBERTEC's open-source monitoring for PostgreSQL only (BSD license). It runs SQL queries on a schedule, keeps the results in a PostgreSQL database of its own, and shows them in a Grafana of its own: nothing is shared with PMM. What it has that PMM lacks: schema and privilege changes over time, recommendations (indexes to add or drop, superusers, disabled triggers), bloat estimates, autovacuum and sequence health.

The lab can run CYBERTEC's all-in-one demo image on the PMM server, as a container of its own. It is not part of `site.yml`:

```bash
cd labs/postgresql-single/ansible
ansible-playbook pgwatch-demo.yml                              # after site.yml; about 1 minute
ssh -L 3001:localhost:3001 -L 8080:localhost:8080 pmm-server   # keep it open while you look
```

- **Grafana:** http://localhost:3001, user `admin`, password in `ansible/credentials/pgwatch_demo_grafana_password`. Port 3001: the lab's own Grafana has 3000. Start with "0. Health Check" and "2. Database Overview": 22 dashboards in all, data after 2 to 3 minutes.
- **pgwatch's web UI:** http://localhost:8080, user `admin`, password in `ansible/credentials/pgwatch_demo_web_password`. It lists the monitored databases and their metrics, and shows pgwatch's log.
- **Only through the tunnel:** both listen on the PMM server's localhost, so nothing new is open to the internet.
- **What it monitors:** every database of `postgresql-source`, found by pgwatch itself (its "continuous discovery"), also ones created later. Each shows in the dashboards' database list as `postgresql-source_<database>`, for example `postgresql-source_shop`. pgwatch connects as the user `pgwatch` (`pg_monitor`, statistics only) and collects its "exhaustive" set of metrics plus the checks of the "Recommendations" dashboard.
- **A new database** gets measurements within about 2 minutes (88 s in a test), without any change to pgwatch: pgwatch looks for new databases every 2 minutes.
- **Connections grow with the databases:** pgwatch opens up to 2 connections per database here (`pgwatch_demo_connections_per_db`; pgwatch's own default is 4). The `pgwatch` user's connection limit (20) has to allow databases × 2, plus a few: 30 databases would need about 65. When the limit is too low, PostgreSQL refuses pgwatch ("too many connections for role") and the newest databases get almost no measurements.
- **Empty on purpose:**
  - The statement dashboards ("3. Query Performance Analysis", "Single query details"): the lab loads `pg_stat_monitor` for PMM and not `pg_stat_statements`, so those metrics are left out.
  - "System Stats": CPU, memory and disk come from Python functions inside PostgreSQL.
  - "Server Log Events": pgwatch reads the log only when it runs on the database server.
  - "PgBouncer stats", "Pgpool Stats", "Replication": the lab has none of these.
- **Version 5.3.0, not the newest:** the 6.0.0 demo image cannot start its own PostgreSQL (it preloads TimescaleDB, which that image lacks).
- **A fix the playbook applies to the demo's Grafana:** the image defines its data source with the database name where Grafana 12 no longer looks. Without the fix every panel shows N/A, and Explore says "You do not currently have a default database configured for this data source". If the container is ever restarted, run `pgwatch-demo.yml` again.
- **What it costs the PMM server:** 200 to 470 MB of memory and 2.2 GB of disk for the image.
- **A demo:** one container with everything in it, the way CYBERTEC offers it for trying pgwatch out. A lasting setup would run the collector, its database and its Grafana as services of their own.

## Audit: who changed what

[pgAudit](https://github.com/pgaudit/pgaudit) writes every administrative change to the server log, for every user:

| Logged | Not logged |
|---|---|
| All DDL: `CREATE`, `ALTER`, `DROP` of any object, also when run inside a function or a `DO` block; `COMMENT`; `ALTER SYSTEM` | `SELECT`, `INSERT`, `UPDATE`, `DELETE`: the application's traffic never reaches the audit log |
| Roles and privileges: `GRANT`, `REVOKE`, `CREATE` / `ALTER` / `DROP ROLE`, with the password shown as `<REDACTED>` | `TRUNCATE`: pgAudit classes it as a write, with the three above |
| | Killing a session, promoting a replica: these are `SELECT`s of built-in functions. Also `VACUUM` |

The audit lines carry the usual prefix (time, process, user, database, application, client address) and then `AUDIT:`. Find them with:

```bash
ssh postgresql-source
sudo sh -c 'grep AUDIT: /var/lib/pgsql/17/data/log/postgresql-*.log' | tail
```

```
2026-10-11 16:09:24.495 UTC [16191] shop_migrator@shop app=liquibase client=10.0.0.13 LOG:  AUDIT: SESSION,1,1,DDL,ALTER TABLE,TABLE,shop.orders,ALTER TABLE shop.orders ADD COLUMN labapp_scenario_column integer,<not logged>
```

The `grep` runs in a root shell because only `postgres` and root can read the log directory. A line looks like this one, from the lab. After `AUDIT:` come: `SESSION`, the statement and sub-statement numbers, the class (`DDL` or `ROLE`), the command, the object's type and name, and the statement.

- **The classes are one setting:** `postgresql_audit_log` (default `ddl, role`). pgAudit can also be set per user with `ALTER ROLE ... SET pgaudit.log`, for example `all` for the accounts that administer the database.
- **`log_statement` is off,** because pgAudit replaces it. PostgreSQL's own DDL logging would write each change a second time, and a `CREATE USER ... PASSWORD '...'` in clear text.
- **A superuser can switch the audit off,** so it is not proof against the people it audits unless the log also leaves the server.
- **A statement is logged when it runs.** A DDL statement that is cancelled while it still waits for its lock leaves no audit line.
- **A `DROP` writes one line for every object that goes with it.** `DROP TABLE shop.orders CASCADE` leaves 61 lines: the table, its sequence, 5 indexes, 12 constraints, 4 column defaults, and 38 triggers: the 36 internal ones of its foreign keys and the shop's own two (updated_at and the status history). The table's own line is the one with `DROP TABLE,TABLE,`.
- **A refused statement gets no audit line, but it is still in the log.** When a user lacks the permission (`must be owner`, `permission denied`), PostgreSQL itself logs the error and, on the next line, the full statement with the user, application and client address. That covers every refused command, `TRUNCATE` and `pg_terminate_backend()` included. Find them with `grep -B1 STATEMENT:` or by the error text.
- **A failed `CREATE ROLE ... PASSWORD` puts the password in the log.** pgAudit hides passwords in its own lines, but the error line above carries the statement as it was typed. Set passwords with `\password` in psql, which sends only the hash.

## TLS: the lab CA

As in production, a small CA of the lab's own signs one certificate per PostgreSQL server:

- **The CA:** `ansible/credentials/lab-ca.key` and `lab-ca.crt` (EC P-256, 10 years), created on your machine by the first deploy and kept with the passwords. Its key never leaves your machine.
- **Each server** makes its own key (`/etc/pki/tls/private/postgresql.key`, root and postgres only) and sends only a certificate request to your machine. The CA signs it: `/etc/pki/tls/certs/postgresql.crt`, valid 825 days, with the server's name and IP. The CA's certificate is next to it, `lab-ca.crt`.
- **Outside the data directory,** so a restore doesn't bring another server's key along: a replica built from the source's backup keeps its own, and a promoted replica has its own certificate already.
- **`ssl = on`** (`conf.d/03-ssl.conf`). Clients that ask for nothing (libpq's default, `sslmode=prefer`) use TLS by themselves: see `SELECT * FROM pg_stat_ssl`. Only the replication user `replicator` must use TLS (`hostssl` in `pg_hba.conf`); the others may still connect without.
- **Encrypted, not checked:** the replica connects with `sslmode=require`, which encrypts but doesn't check the certificate. `sslmode=verify-full` with `sslrootcert=lab-ca.crt` also checks that the lab CA signed it and that the name or IP matches. The certificates are made for that already; the clients don't ask for it yet.
- **A new certificate:** delete the server's `postgresql.crt` and run the playbook (a reload, no restart). A new CA: delete `lab-ca.*` in `ansible/credentials/` and every server's certificate.

## Backups: pgBackRest and the S3 bucket

Terraform creates an S3 bucket for pgBackRest and the pg_dump backups, gives `postgresql-source` an IAM role to use it (no keys on the server), and puts the repository's passphrase in Secrets Manager. The playbook (role `pgbackrest`) sets pgBackRest up in the order you would by hand:

1. **`/etc/pgbackrest.conf`**, every setting commented. The repository is encrypted: the server reads the passphrase from Secrets Manager with its role.
2. **The stanza** `postgresql-single`: the repository's control files in the bucket, below `/pgbackrest/postgresql-single`. They hold the cluster's version and system identifier, so the repository accepts WAL and backups only from this cluster. Created once, on a new lab.
3. **WAL archiving** in `conf.d/02-pgbackrest.conf`: `archive_mode`, `archive_command` (pgBackRest's `archive-push`) and `archive_timeout = 60s`, then a restart. It is written only after the stanza exists: an `archive_command` that keeps failing makes `pg_wal` grow until the disk is full.
4. **`pgbackrest check`** on every run: it forces a WAL switch and waits until the segment is in the bucket. If it isn't, the playbook fails there.

### The backup script

The playbook (role `postgresql_backup_script`) installs [`postgresql_backup_v1_aws.sh`](https://github.com/xXSAPXx/dba-ops-scripts/tree/main/postgresql_prod_backup_scripts) from dba-ops-scripts as on a production server: in `/opt/scripts`, with its log rotation and cron. At the end of a deploy it takes the first full backup, so the incremental backups have one to build on and the lab has a backup to restore from at once.

| When (UTC) | Option | What |
|---|---|---|
| Monday and Friday 02:00 | `--pgbackrest` | full backup into pgBackRest's repository |
| The other days 02:00 | `--pgbackrest_incremental` | what changed since the last backup of the chain |
| Every day 04:00 | `--pg_dump` | every database and the roles, as an encrypted archive in `pg_dump/`. S3 deletes the archives after 7 days (`pg_dump_retention_days` in `terraform.tfvars`) |

The schedule is `postgresql_backup_script_cron`: for a lab session of a few hours, set a faster one in `ansible/group_vars/postgresql.yml` (an example is in the role's defaults). By hand, as root:

```bash
ssh postgresql-source
sudo /opt/scripts/postgresql_backup_v1_aws.sh --pgbackrest               # the shop's 1.7 GB, encrypted: about 75 s, 400 MB
sudo /opt/scripts/postgresql_backup_v1_aws.sh --pgbackrest_incremental   # about 1 minute, 40 MB
sudo /opt/scripts/postgresql_backup_v1_aws.sh --pg_dump                  # about 45 s, a 190 MB archive
sudo less -R /var/log/postgresql_backup.log
sudo -iu postgres pgbackrest --stanza=postgresql-single info
```

- **The lock:** during every backup the script holds the advisory lock `backup_running` in the shop database. Jobs that must not run during a backup take it first: `SELECT pg_try_advisory_lock(hashtextextended('backup_running', 0))` answers `f` while a backup runs.
- **Metrics:** `node_postgresql_backup_*`, `node_postgresql_incremental_backup_*` and `node_postgresql_logical_backup_*`, through node_exporter's textfile folder into the lab's Prometheus, and on [the backups dashboard](#the-backups-dashboard).
- **`/backup`:** the newest pg_dump folder (unencrypted, for a day or two) and 3 days of archives.
- **pgBackRest by hand** works as before, as `postgres` (`pgbackrest --stanza=postgresql-single --type=full backup`), without the lock and the metrics.

How the script works, step by step: [its workflow](https://github.com/xXSAPXx/dba-ops-scripts/blob/main/postgresql_prod_backup_scripts/postgresql_backup_workflow.md).

### The WAL archiving monitor

Between two backups, point-in-time recovery depends on every WAL segment reaching the bucket. The playbook (role `postgresql_wal_monitor`) installs [`postgresql_wal_monitor_v1.sh`](https://github.com/xXSAPXx/dba-ops-scripts/tree/main/postgresql_prod_backup_scripts) from dba-ops-scripts as on a production server: in `/opt/scripts`, with its log rotation and cron.

| When (UTC) | Option | What |
|---|---|---|
| Every minute | `--archive_status` | `pg_stat_archiver`, the WAL waiting in `pg_wal/archive_status`, `pg_wal`'s size and free disk, the replication slots, and pgBackRest's logs for dropped WAL. It logs only a change: archiving fails or works again, WAL was dropped, PostgreSQL stops answering, a slot is lost |
| Every hour at :15 | `--check` | `pgbackrest check`: a WAL switch, and a wait until that segment is in the bucket |
| Sunday 06:00 | `--verify` | `pgbackrest verify`: reads and checks every backup and WAL file in the bucket |

The schedule is `postgresql_wal_monitor_cron`. By hand, as root:

```bash
sudo /opt/scripts/postgresql_wal_monitor_v1.sh --archive_status   # prints everything it reads
sudo /opt/scripts/postgresql_wal_monitor_v1.sh --check            # about 1 s
sudo /opt/scripts/postgresql_wal_monitor_v1.sh --verify           # about 1 minute on a new lab
sudo less -R /var/log/postgresql_wal_monitor.log
```

- **Metrics:** `node_postgresql_wal_archive_*`, `node_postgresql_wal_slot_*` (one series per slot, with the labels `slot` and `slot_type`), `node_postgresql_pgbackrest_check_*` and `node_postgresql_pgbackrest_verify_*`. The slot holding the most WAL: `topk(1, node_postgresql_wal_slot_retained_bytes)`. How much more WAL a slot may hold before PostgreSQL invalidates it (`max_slot_wal_keep_size`): `node_postgresql_wal_slot_safe_bytes`, negative once it is past the limit, and missing on a server without one. All of them are on [the backups dashboard](#the-backups-dashboard).
- **Make it fire:** `labapp scenario run abandoned-slot` leaves a slot that nobody reads. To make archiving fail, add an inline policy that denies `s3:*` on the bucket to the server's role (`terraform output postgresql_iam_role`), and delete it afterwards.
- **Only the primary is watched.** In recovery (a replica, or a point-in-time recovery not ended yet) a run removes the monitor's metrics and ends with exit 0. The replica has the monitor too: it starts watching once the replica is promoted.

Good to know, from the drill below:

- **`pgbackrest verify` does not find a hole of dropped WAL.** When more WAL waits than `archive-push-queue-max`, pgBackRest drops it and PostgreSQL counts it as archived. `verify` passes, and `pgbackrest info` shows no gap. The monitor's drop count (`node_postgresql_wal_archive_dropped_total`) is the only sign. Take a full backup at once; the hole stays in the bucket until the backups before it expire (7 days).
- **Right after a drop, archiving looks healthy** for a minute or two: nothing waits, and the last WAL archived is new. Alert on the drop count, and on `node_postgresql_wal_archive_status` over a window, not only at one moment.
- **`pgbackrest verify` ends with exit 0 when its report says `status: error`**: with a damaged file in the bucket, or with the bucket unreachable. The monitor reads the report, not only the exit code.
- **`--verify` and a full backup slow each other down:** in the lab, a full backup took 71 s instead of 21 s. Keep them apart.

### The backups dashboard

Grafana's **Lab → PostgreSQL backups detail** shows both scripts' metrics. The playbook loads it from dba-ops-scripts (`postgresql_prod_backup_scripts/grafana/`): the file production imports, unchanged.

- **Summary:** the oldest full, incremental and pg_dump backup, the VMs with failures, the lowest `/backup` free space, and the tables **Every VM** and **pg_dump**. Then WAL archiving: the VMs with archiving not OK, the oldest WAL waiting, the WAL dropped in 7 days, the lowest `pg_wal` disk free, the slot holding the most WAL, check or verify failing, and the table **WAL archiving**.
- **Then a row each** for full backups, incremental backups, pg_dump, WAL archiving, replication slots, and `pgbackrest check` and `verify`: ages, results, run times and sizes over time. The slots table's **Until lost** is the WAL a slot may still hold before PostgreSQL invalidates it: orange under 2 GB, red under 1 GB.
- **At the top:** Environment (the data source: the lab has one, its Prometheus) and VM.
- **A new lab shows** the first full backup, archiving from the first minute, and `check` from the first :15. The incremental, pg_dump and verify panels stay empty until their first run (the schedules above, or by hand). Prometheus keeps 1 day, so the 7-day panels show at most a day.
- **Not loaded: its sister, PostgreSQL backups overview,** for production with several environments. It has one block per environment, each the detail's Summary with its own data source. Grafana asks for those data sources on import (Dashboards → Import); its file provisioning, which the lab uses, doesn't fill them in.
- **Grafana's version:** the dashboards were built and checked on Grafana 11.1.13, production's version, imported by hand. The lab runs 13.3.0, unless you deploy with `-e prometheus_grafana_grafana_image=grafana/grafana:11.1.13`. On 13.3.0 every panel's query answers once its script has run (deploy of 6 December 2026).
- **The run time and size panels draw one point per backup:** when the backup's date changes, or when it first appears (a server's first backup of each kind). Until 6 December 2026 they missed that first one. After a gap of more than 5 minutes in the metrics (node_exporter or Prometheus down), the last backup can be drawn a second time.

### pgBackRest's settings

Why each setting:

| Setting | Value |
|---|---|
| `repo1-type`, `repo1-s3-bucket`, `repo1-s3-region`, `repo1-s3-endpoint` | `s3`, the bucket and region from Terraform (`terraform output backup_bucket`) |
| `repo1-s3-key-type` | `auto`: the credentials come from the server's IAM role |
| `repo1-path` | `/pgbackrest/postgresql-single`: one folder per cluster |
| `repo1-cipher-type`, `repo1-cipher-pass` | `aes-256-cbc` and the passphrase from Secrets Manager: the repository is encrypted. The backup script encrypts the pg_dump archives with the same passphrase (gpg) |
| `repo1-retention-full-type`, `repo1-retention-full` | `time` and `7`: any moment of the last 7 days stays restorable |
| `repo1-bundle`, `repo1-block` | `y`: small files bundled (fewer S3 requests); incremental backups store only the changed blocks of a file |
| `process-max` | the server's vCPUs |
| `compress-type` | `zst` |
| `start-fast` | `y`: a backup starts with an immediate checkpoint instead of waiting for the next one |
| `archive-async`, `spool-path` | `y`: `archive_command` returns at once, a background process uploads several segments in parallel |
| `archive-push-queue-max` | `4GB`: if more WAL than that waits for the bucket, pgBackRest drops it so `pg_wal` can't fill the disk. PostgreSQL stays up, but point-in-time recovery across the gap is lost until the next backup |
| `delta` | `y` for `restore` only (`[global:restore]`): a restore into the existing data directory rewrites only the files that differ. A backup picks the changed files by size and timestamp; checksumming every file would read the whole database each time. pgBackRest turns delta on by itself, with a warning, when a timestamp looks wrong or after a timeline switch (a restore). |
| `log-level-file`, `log-level-console` | `detail` in `/var/log/pgbackrest/`, `info` on screen |

Good to know:

- **The passphrase is the backups.** It is in Secrets Manager as `postgresql-single/pgbackrest-cipher-pass` (`terraform output secrets`; read it with `aws secretsmanager get-secret-value --secret-id postgresql-single/pgbackrest-cipher-pass --query SecretString --output text`) and in `/etc/pgbackrest.conf` (root and postgres only). Without it neither the repository nor the pg_dump archives can be read, and a repository's passphrase can't be changed: a new passphrase needs a new repository. The lab deletes it at once, together with the bucket.
- **A lab deployed before the encryption** has an unencrypted repository, which the encrypted configuration can't open: the playbook's `check` fails there. Destroy the lab and deploy it again.
- **`ALTER SYSTEM` overrides the files in `conf.d/`.** An `archive_mode` set by hand in `postgresql.auto.conf` wins over `02-pgbackrest.conf`.
- **In `/etc/pgbackrest.conf`, a comment goes on its own line.** pgBackRest reads `process-max=2 # comment` as the value `2 # comment`.
- **A restore puts back everything in the data directory, the server log in `log/` and the settings in `conf.d/` included.** Copy `log/` somewhere else first; afterwards, `ansible-playbook site.yml` writes the current settings again (a restart).
- **WAL summaries are on** (`summarize_wal`, in `01-lab.conf`): PostgreSQL 17 records which blocks changed, so `pg_basebackup --incremental` reads only those. pgBackRest doesn't use them.

How the bucket is set up, and why:

- **Private and encrypted:** Block Public Access fully on, ACLs off, SSE-S3 encryption. The bucket policy refuses requests without TLS and anyone outside the AWS account.
- **The server can reach it only from the VPC:** its role may list, read, write and delete in `pgbackrest/` and `pg_dump/` and nowhere else, and only through the VPC's S3 gateway endpoint. Backup traffic doesn't go through the NAT gateway, which charges per GB. Your own admin user is not limited to the VPC, so the console, the AWS CLI and `terraform destroy` work from your machine.
- **pgBackRest decides what to keep, never S3.** pgBackRest's retention deletes whole backups together with the WAL they need. An S3 rule that deleted files by age would break the repository: its control file `archive.info` is written once and stays old, and newer backups point to files of older ones. With `archive.info` gone, every WAL upload fails and `pg_wal` fills the disk. The only age rule is on `pg_dump/`: each archive there stands alone, so S3 deletes them after `pg_dump_retention_days`.
- **Versioning as a safety net:** whatever pgBackRest deletes or overwrites stays recoverable as an older version for 7 days, then S3 removes it. Unfinished uploads are aborted after a day.
- **Destroyed with the lab:** `terraform destroy` deletes every object and version, then the bucket. No Object Lock, which would keep the bucket after the lab is gone.
- **Not for production as is:** a second copy (another region or AWS account), Object Lock against deletion, and the passphrase kept outside AWS too belong there.

## A replica, on demand

`postgresql-replica`: a streaming replica of `postgresql-source`, asynchronous, through a replication slot, over TLS. It is built from the latest backup in pgBackRest's repository, as production builds them. Add it when you need it:

```bash
cd labs/postgresql-single/terraform
terraform apply -var postgresql_replica=true    # one more server, about $0.03 per hour

cd ../ansible
ansible-playbook site.yml                        # sets it up like the source, then builds it (replica.yml)
```

What the playbook does:

1. **The replica** gets what every PostgreSQL server gets: its disks, PostgreSQL with its own certificate, pgBackRest's configuration (no stanza: the repository is the source's) and node_exporter.
2. **On the source:** the user `replicator` (`REPLICATION`, at most 5 connections), a `hostssl` line for it from the replica's IP only, and a physical replication slot `postgresql_replica`: the source keeps every WAL file the replica hasn't received.
3. **On the replica:** `pgbackrest restore --type=standby` of the latest backup. It replays the WAL from the bucket (`restore_command`), then streams from the source through the slot, with `sslmode=require`. The connection settings are in `postgresql.auto.conf`, the password in `~postgres/.pgpass`.
4. **Checks:** the playbook waits until the replica streams, and fails if the source doesn't see the connection encrypted. Then the replica is registered in PMM and gets the WAL monitor, which waits while it is a replica.

A replica that is a standby already is left alone: running the playbook again changes nothing. `ansible-playbook replica.yml` runs only these steps. To build it again from scratch, remove it and add it again.

Watch it:

```sql
-- on the source
SELECT application_name, state, sync_state, write_lag, replay_lag FROM pg_stat_replication;
SELECT r.application_name, s.ssl, s.version FROM pg_stat_replication r JOIN pg_stat_ssl s USING (pid);
SELECT slot_name, active, wal_status, pg_size_pretty(safe_wal_size) FROM pg_replication_slots;
-- on the replica
SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver;
SELECT pg_is_in_recovery(), now() - pg_last_xact_replay_timestamp() AS replay_delay;
```

**Remove it:** `terraform apply` without the variable. The slot stays on the source, as when a production replica goes away without being decommissioned: the source keeps WAL for it, the WAL monitor reports it not in use, and the backups dashboard shows it holding more and more WAL. The last step of a decommission is to drop it:

```bash
ssh postgresql-source
sudo -u postgres psql -c "SELECT pg_drop_replication_slot('postgresql_replica')"
```

The next playbook run removes the `hostssl` line. PMM keeps the removed server, shown as down, until you remove it in PMM's Inventory.

Good to know:

- **Asynchronous:** a commit on the source doesn't wait for the replica. At a failover, what the replica hadn't received yet is lost.
- **`max_slot_wal_keep_size = 5GB`** (`conf.d/01-lab.conf`): a slot can't make the source keep more than 5 GB of WAL. A replica that falls that far behind, or a slot nobody reads, is invalidated (lost) instead of filling `pg_wal`'s disk. `node_postgresql_wal_slot_safe_bytes` (Until lost, on the backups dashboard) shows how much WAL is left before that.
- **A lost slot doesn't need a new replica, but it needs a new slot.** The replica reads the WAL it missed from the bucket (`restore_command`), then streams through the lost slot again. The slot keeps no WAL for it any more, though, and `wal_status` no longer says `lost` (it shows `unreserved`); only `invalidation_reason` does. The WAL monitor reports it lost. Create it again (the replica is down for seconds):
  ```bash
  ssh postgresql-replica 'sudo systemctl stop postgresql-17'
  ssh postgresql-source "sudo -u postgres psql -c \"SELECT pg_drop_replication_slot('postgresql_replica')\" -c \"SELECT pg_create_physical_replication_slot('postgresql_replica', true)\""
  ssh postgresql-replica 'sudo systemctl start postgresql-17'
  ```
- **`hot_standby_feedback` is off** (PostgreSQL's default): a long query on the replica can be cancelled when VACUUM on the source removes rows it still reads (`canceling statement due to conflict with recovery`).
- **The source's settings come along** with the restore (`conf.d/`, `pg_hba.conf`): the playbook writes the replica's own again before it starts.

## Reset the shop database

To get the shop back after something that can't be repaired, without a restore (for the `dropped-table` scenario, a point-in-time restore is the real way back: see the backups above), drop the database and let the playbook build it again. It generates new data, so order numbers and amounts differ from before.

```bash
ssh pmm-server
sudo systemctl stop labapp-workload
psql -h postgresql-source -U dba postgres -c 'DROP DATABASE shop WITH (FORCE)'
exit

cd labs/postgresql-single/ansible
ansible-playbook site.yml        # creates the database, runs the migrations, generates the data, starts the workload
```

It takes up to 8 minutes, most of it the data. The audit log keeps the `DROP DATABASE`, like every other schema change.

## Break, fix, reset

Break whatever you like on the servers. Running `ansible-playbook site.yml` again puts everything Ansible manages back into the known-good state: packages, configuration files, the `pmm` user, services and the PMM registration. It changes only what differs. It does not restore data you deleted.

## Tear down

```bash
cd labs/postgresql-single/terraform
terraform destroy
```

This also removes the SSH config and the inventory. The passwords stay in `ansible/credentials/` and are reused on the next deploy. The passphrase's secret is deleted at once, together with the bucket and the backups it encrypts.

## Tested

The deploy of 9 November 2026, from scratch, checked Prometheus and Grafana next to PMM (Grafana 13.3.0):
- **Prometheus** scrapes itself, Grafana, labapp's probe and workload, and node_exporter on `postgresql-source`, found through the EC2 API. Every target is up.
- **Lab: Application** is in Grafana's folder "Lab", and every panel's query returns data.
- **PMM's folder "Lab"** has only **PostgreSQL lock blocking**, and labapp's services are no longer in PMM.
- **The probe:**
  - 8 seconds of `default_transaction_read_only` were measured as an 8.033 s write outage (`ReadOnlySqlTransaction`), while reads went on.
  - A PostgreSQL restart was measured as 1.350 s (`AdminShutdown`).
  - Both are on the dashboard as red time ranges with their error. Batch jobs are marked too.
- **The pgwatch demo** runs next to the lab's Grafana: its Grafana is on 3001, the lab's on 3000.
- **Running the playbook again** changes nothing.

The deploys of 22 November 2026 checked pgBackRest (2.60.0, Percona's package), first set up by hand, then by the playbook:
- **From scratch** (Terraform 170 s, playbook 890 s): the role created the stanza in the empty bucket, turned archiving on and `check` passed. The shop's data generation produced 257 WAL segments (about 4 GB); all reached the bucket, with no failed attempt.
- **Over a lab set up by hand,** after `ALTER SYSTEM RESET ALL`: the stanza was found and left alone, and the archive settings moved to `02-pgbackrest.conf`.
- **Running the playbook again** changes nothing.
- **Backups:** a full backup took 24 to 26 s (1.7 GB, 346 MB in the bucket), an incremental 17 to 19 s (32 to 35 MB). With `delta=y` for backups, the incremental still checksummed all 1,851 files, 1,757 of them unchanged, which is why delta is now for restores only.
- **A restore into the running data directory** (`--delta`, the full backup plus one incremental, `--type=immediate`):
  - With PostgreSQL still running, pgBackRest refuses: `unable to restore while PostgreSQL is running`.
  - With PostgreSQL stopped: 21 s, then 3 WAL segments from the bucket and 0.14 s of redo. PostgreSQL opened on timeline 2, and the shop's orders ended at the moment the incremental backup did.
  - The restore also put back the backup's `conf.d/01-lab.conf` and `log/`. A playbook run wrote the current settings again.

The deploy of 26 November 2026, from scratch (Terraform 164 s, playbook 886 s), checked the encrypted repository and the backup script:
- **Encryption:** the repository was created encrypted (`aes-256-cbc`), with the passphrase from Secrets Manager. The passphrase was in none of the playbook's output.
- **The setup:** `/backup` is mounted. The installed script differs from the one in dba-ops-scripts only in its bucket. The cron file, the log rotation and both lifecycle rules of the bucket are in place.
- **The first full backup**, by the last play: 21 s, 324 MB in the bucket.
- **The script by hand:** an incremental in 15 s (29 MB), and a pg_dump in 21 s, its 168 MB archive uploaded to `pg_dump/`.
- **From cron:** an incremental started by cron itself ran like the others (16 s), with its metrics.
- **Metrics:** every `node_postgresql_*` metric reached Prometheus.
- **Running the playbook again** changes nothing.

The deploy of 28 November 2026, from scratch (Terraform 134 s, playbook 917 s), drilled the WAL archiving monitor (pgBackRest 2.60.1):
- **The setup:** the installed monitor differs from the one in dba-ops-scripts only in its stanza. During the shop's data generation (about 4 GB of WAL) at most 4 segments waited, for at most 1 s, and the monitor logged nothing: nothing changed. Over the deploy and the drill, cron ran it 57 times; it logged 17 of them, each a change or a drop.
- **The bucket blocked** (an IAM Deny on the server's role): the next run logged "archiving fails", and the WAL waiting and its age climbed. `--check` failed on the 403. `--verify` failed: its report said `status: error`, with exit 0. Unblocked, the first run after the change logged "archiving works" again.
- **Dropped WAL** (bucket blocked, `archive-push-queue-max=64MB`, about 150 MB of writes): pgBackRest dropped 12, then 5, 5 and 5 segments. The monitor counted 27, exactly the jumps in `pg_stat_archiver`'s archived count and the 27 segments missing in the bucket. A log rotation by pgBackRest's own logrotate (`copytruncate`) in the middle counted nothing twice. `verify` and `info` showed no hole.
- **During a full backup:** `--check` passed (25 s instead of 1 s), and `--verify` passed with a warning about the unfinished backup. During an `expire` of the oldest backup, `--verify` passed.
- **A damaged WAL file** in the bucket: `--verify` failed on `checksum invalid: 1`; with the file put back, it passed.
- **Replication slots:** `abandoned-slot` showed in the metrics as `debezium`, not in use, holding 110 MB. With `max_slot_wal_keep_size = 64MB` PostgreSQL invalidated it, and the next run logged the slot as lost.
- **PostgreSQL stopped:** "no answer" was logged, and the WAL waiting and `pg_wal` still came in from the disk. **Frozen** (the postmaster stopped with `SIGSTOP`): the run ended after 22 s, with "no answer within 20s".
- **Point-in-time recovery with pause:** while paused in recovery, the metrics were removed and `--check` ended with exit 0. After the resume, on timeline 2, the next run logged "archiving works" and `--check` passed.
- **Run locks:** a second `--verify` during the first was refused, and `--archive_status` ran every minute during `--verify`.

The deploy of 6 December 2026, from scratch (Terraform 142 s, playbook 913 s), checked TLS, the replica and the slot limit (PostgreSQL 17, Grafana 13.3.0):
- **TLS:** the lab CA was created on the Ansible machine and signed `postgresql-source`'s certificate (its name and IP in it, `openssl verify` OK). The labapp probe and the shop workload connected with TLSv1.3 by themselves; PMM's agent connects locally without. SELinux enforcing: no denial, the key in `/etc/pki/tls/private` included.
- **Running the playbook again** changes nothing: without the replica (244 s) and with it (297 s).
- **The backups dashboard** is in Grafana's folder "Lab"; every panel's query answers once its script has run, except the first backup in the run time and size panels (fixed the same day in dba-ops-scripts, see [the backups dashboard](#the-backups-dashboard)).
- **`max_slot_wal_keep_size`:** `abandoned-slot`'s slot showed 5.3 GB until lost. Lowered to 64 MB with `ALTER SYSTEM`: -11 MB, and "past max_slot_wal_keep_size: lost at the next checkpoint". After a `CHECKPOINT` the slot was lost, logged, without `safe_bytes`.
- **The replica** (Terraform 50 s, playbook 392 s): restored from the first full backup and streaming after 10 s, over TLSv1.3 (`TLS_AES_256_GCM_SHA384`), async, with its own certificate. `replicator` without TLS was refused: `no pg_hba.conf entry for replication connection ... no encryption`. The WAL monitor on the replica waits (exit 0, no metrics); PMM monitors it.
- **The replica's slot lost** (replica stopped, 138 MB of WAL with the limit at 64 MB, `CHECKPOINT`): started again, the replica read the missing WAL from the bucket and streamed through the lost slot again, `wal_status` `unreserved`, `invalidation_reason` `wal_removed`. The WAL monitor first reported the slot healthy again; it now reads `invalidation_reason` and reports it lost. Created again (the three commands above): reserved and streaming, the replica down for 20 s.
- **The replica removed:** its slot stayed, not in use, with "5.0G more before it is lost". The next playbook run removed its `hostssl` line (a reload). The slot dropped by hand, its metrics went with the next run. PMM keeps the server, its agent disconnected.

The deploy of 25 December 2026, from scratch with the replica (Terraform 161 s, playbook 1,127 s, about 140 s of it for the replica), checked the move from Percona's PostgreSQL packages to PGDG's (PostgreSQL 17.12, pgBackRest 2.60.2, PMM 3.12.0):
- **PostgreSQL:** the same configuration files, no error in them and no restart pending. pg_stat_monitor and pgAudit work, `pg_repack` rebuilt a test table. SELinux enforcing: no denial on either server.
- **The application:** about 22,000 requests in 5 minutes without an error, over TLSv1.3; every changeset applied. A PostgreSQL restart was measured as 1.699 s.
- **Backups:** the first full backup (324 MB in the bucket), an incremental in 17 s (53 MB) and a pg_dump in 26 s (168 MB) with the backup script. The WAL monitor's `--check` and `--verify` passed.
- **The replica:** restored from the first full backup, streaming over TLSv1.3.
- **Monitoring:** PMM has the metrics and the queries of both servers, and showed the blocker of `forgotten-transaction` and its waiting sessions. Every target in Prometheus is up, and no panel of the lab's Grafana dashboards has an error.
- **The tools:** pg_activity and pgBadger as PGDG packages; pg_top without the libpq warning that needed a wrapper before.
- **Running the playbook again** changes nothing (296 s, with the replica).

A second deploy on 25 December 2026, from scratch with the replica (Terraform 161 s, playbook 1,007 s: 19 min 28 s), checked `vm_config_v3.sh` and the swap file:
- **The script's report** passes on both database servers. Its open points are the huge pages and the memory overcommit. SELinux enforcing, without a denial.
- **All three servers rebooted at once:** back in 31 s. Swap, disk settings and the kernel's settings were in place, Transparent Huge Pages are off from the boot on, the replica streams over TLSv1.3 again, pgBackRest's `check` passes and the application continued.
- **Running the playbook again** changes nothing (308 s, with the replica).
