# Digital Loan Portal (DLP)

Loan origination for banks and microfinance institutions. Staff capture, review, approve and disburse loan applications under maker-checker controls; every change flows in real time into an analytical warehouse for portfolio reporting. The data layer is built for resilience and confidentiality: a three-node PostgreSQL cluster with automatic failover, encryption in transit and at rest, and append-only audit trails.

**Version 1.0.0** (`VERSION`). The demo environment runs with synthetic customer data; see [docs/DEMO.md](docs/DEMO.md) for a guided walkthrough.

## Contents

- [Features](#features)
- [Architecture](#architecture)
- [Technology](#technology)
- [Services](#services)
- [Getting started](#getting-started)
- [Configuration](#configuration)
- [Operations](#operations)
- [Health check](#health-check)
- [Security](#security)
- [Project structure](#project-structure)
- [Documentation](#documentation)
- [Development](#development)
- [Troubleshooting](#troubleshooting)

## Features

**Loan portal**
- Submit, review, approve, reject, cancel and disburse loan applications
- Maker-checker: nobody approves an application they submitted, or disburses one they approved
- Second approval above a configurable amount (default 50,000)
- Reason codes for rejections and cancellations, and a full history per application
- Amendments and deletions require an approved change request
- Portfolio analytics with charts, read from the warehouse

**Administration**
- Users, roles (built-in and custom) and change approvals
- Activity and sign-in logs with export
- Live alerts to Admin and Superadmin about other users' activity
- Superadmin can unlock locked accounts

**Data platform**
- Batch ETL from PostgreSQL into ClickHouse dimensions and facts
- Real-time CDC into ClickHouse, monitored in the portal's CDC Control Room
- PostgreSQL with one primary and two standbys; optional automatic failover
- The same password policy for portal accounts and PostgreSQL accounts
- Encryption in transit (TLS everywhere) and at rest (customer fields, warehouse disk, backups)

## Architecture

```text
                         Browser
                            |
                  Loan portal and API (FastAPI, HTTPS :8443)
                            |
         +------------------+------------------------------+
         |                                                 |
   PostgreSQL cluster (OLTP)                        ClickHouse (warehouse)
   dlp-postgres-primary   primary :5432                 dim_*, fact_*  <--- Python ETL
   dlp-postgres-standby1  standby :5433                 cdc_events     <--- CDC consumer
   dlp-postgres-standby2  standby :5434                                       ^
         |                                                                  |
         +--> Debezium (Kafka Connect) --> Kafka --------------------------+
```

- The ETL owns the warehouse dimensions and facts. CDC lands raw events only, so never point a second writer at `dim_*` or `fact_*`.
- Applications connect to the network name `postgres`, which always belongs to the primary. After a failover a standby takes over the container `dlp-postgres-primary`, so no application changes. Existing clients such as Airflow keep using the older name `postgres-lab`.
- A commit is confirmed only after a standby has also written it to disk.

## Technology

| Area | Technology |
|---|---|
| Portal | Python 3.12, FastAPI, SQLAlchemy, psycopg 3; HTML, Bootstrap 5, SweetAlert2, Chart.js |
| Database | PostgreSQL 17 with `credcheck` and `pg_cron`, streaming replication |
| Warehouse | ClickHouse |
| CDC | Debezium 3.2 (Kafka Connect), Apache Kafka 3.9 (KRaft), Python consumer |
| Tools | Kafka UI, Mailpit (local email), Docker Compose, PowerShell |

## Services

| Service | Container | Address | Purpose |
|---|---|---|---|
| Loan portal | `dlp-portal` | https://localhost:8443 | Portal and API; API reference at `/docs`. http://localhost:8000 redirects |
| PostgreSQL primary | `dlp-postgres-primary` | `localhost:5432` | Reads and writes; TLS required |
| PostgreSQL standbys | `dlp-postgres-standby1`, `-standby2` | `localhost:5433`, `localhost:5434` | Read only, same accounts; TLS required |
| Warehouse | `dlp-clickhouse` | https://localhost:8123 | ClickHouse; HTTPS only |
| Event streaming | `dlp-kafka` | `localhost:29092` | Kafka; TLS only |
| CDC connector | `dlp-kafka-connect` | http://localhost:8083 | Debezium connector API |
| CDC consumer | `dlp-cdc-consumer` | | Lands change events in the warehouse |
| Kafka UI | `dlp-kafka-ui` | http://localhost:8088 | Topics and messages |
| Mail | `dlp-mail` | https://localhost:8025 | Inbox for password reset emails (Mailpit) |

Images: `dlp/portal` and `dlp/cdc-consumer` (built here, tagged with the version), `dlp-postgres:17` (PostgreSQL with the password policy extensions); third-party images are pinned to exact versions.

Everything except the portal listens on this computer only. Certificates come from a local CA; trust it once as described in [docs/ENCRYPTION.md](docs/ENCRYPTION.md). The PostgreSQL cluster runs as its own Compose project (`dlp-postgres`) from `C:\DataEngineering\postgres-cluster`, with its Compose overlays in `database/`, because other systems such as Airflow share it.

## Getting started

### Requirements

- Windows with Docker Desktop
- PowerShell 5.1 or later
- About 6 GB of free memory for all containers

### First setup

Follow [docs/SETUP.md](docs/SETUP.md). In short:

1. Create the `loan_oltp` database and the `etl_user` account in PostgreSQL.
2. Copy `.env.example` to `.env` and fill in every value. Never commit `.env`.
3. Create the keys and certificates: `security\init.ps1` ([docs/ENCRYPTION.md](docs/ENCRYPTION.md)).
4. Enable logical replication and register the Debezium connector.
5. Start the stack, run `security\postgres.ps1`, and run the first ETL load.

### Start and stop

```powershell
docker compose up -d          # start
docker compose ps             # check
docker compose down           # stop (never add -v: it deletes Kafka and ClickHouse data)
```

Rebuild one service after changing its code:

```powershell
docker compose up -d --build --no-deps portal
docker compose up -d --build --no-deps cdc-consumer
```

Then sign in at https://localhost:8443 with the account set in `APP_BOOTSTRAP_USERNAME`. Every new account must change its password at first sign-in.

## Configuration

All settings are in `.env`; `.env.example` lists them.

| Setting | Purpose | Default |
|---|---|---|
| `DATABASE_URL`, `PG_DSN` | PostgreSQL connection for the portal and ETL | required |
| `CLICKHOUSE_*` | Warehouse connection | required |
| `JWT_SECRET_KEY` | Signs sign-in tokens | required |
| `APP_BOOTSTRAP_USERNAME`, `APP_BOOTSTRAP_PASSWORD` | First Superadmin account | required |
| `ACCESS_TOKEN_MINUTES` | Token lifetime; renewed while the user is active | 30 |
| `SESSION_MAX_HOURS` | Absolute session limit | 8 |
| `DUAL_APPROVAL_THRESHOLD` | Amount needing a second approval | 50000 |
| `ETL_OVERLAP_SECONDS` | Re-read window for late commits | 120 |
| `BIND_ADDRESS` | Address of infrastructure ports | 127.0.0.1 |
| `PII_ENCRYPTION_KEY`, `PII_HMAC_KEY`, `CLICKHOUSE_DISK_KEY`, `KAFKA_SSL_PASSWORD` | Encryption keys, created by `security\init.ps1`. Keep a copy offline | required |
| `PG_SSLMODE` | Set to `verify-full` by `security\postgres.ps1` | prefer |

Fixed rules: passwords of 14 or more characters with upper and lower case, a number and a symbol; expiry after 60 days; no reuse of the last 5; lock for 60 minutes after 3 failed sign-ins; sign-out after 15 minutes without activity.

## Operations

### Roles

| Role | Can |
|---|---|
| Superadmin | Everything, custom roles, unlock accounts |
| Admin | Users, change approvals, loan decisions as backup |
| Loan Officer | Submit applications, request changes |
| Credit Manager | Approve or reject others' applications |
| Loan Operations | Disburse approved applications |
| Analyst | View applications and analytics |
| Demo User | Explores the portal and the CDC live demo with demo data |

Procedures for staff are in [docs/SOP-LOAN-PROCESSING.md](docs/SOP-LOAN-PROCESSING.md).

### Everyday commands

```powershell
# Update the warehouse (same as "Update reporting data" in the portal)
docker compose exec portal python etl/run_etl.py

# Logs
docker compose logs --tail 100 portal
docker compose logs --tail 100 cdc-consumer

# CDC connector: connector and task should both be RUNNING
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status | ConvertTo-Json -Depth 8
```

### PostgreSQL cluster

```powershell
$cluster = '.\database\cluster\cluster.ps1'
powershell -NoProfile -ExecutionPolicy Bypass -File $cluster -Action status   # nodes, delay, problems
powershell -NoProfile -ExecutionPolicy Bypass -File $cluster -Action test     # safe check at any time
powershell -NoProfile -ExecutionPolicy Bypass -File $cluster -Action auto     # automatic failover on
powershell -NoProfile -ExecutionPolicy Bypass -File $cluster -Action pause    # before maintenance
```

Every action asks for the `postgres` administrator password and does not store it. Failover, rebuild and automatic mode are described in [docs/POSTGRES-CLUSTER.md](docs/POSTGRES-CLUSTER.md).

### Backups

The cluster protects against a failed node, not against deleted data or a lost computer. Back up regularly and keep copies on another device. Backups are encrypted as they are written; only the holder of `backup.key` can read them.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\security\backup.ps1                       # loan_oltp
powershell -NoProfile -ExecutionPolicy Bypass -File .\security\restore.ps1 -File <backup> -Check  # verify
```

Restoring, full backups and older plain backups are covered in [docs/ENCRYPTION.md](docs/ENCRYPTION.md).

## Health check

Run these after a restart or a change. Each line should match the expected result.

| Check | Command | Expected |
|---|---|---|
| Containers | `docker compose ps` and `docker ps --filter name=postgres` | All `Up`, health `healthy` where shown |
| Portal | `Invoke-RestMethod https://localhost:8443/health` | `status: ok` |
| PostgreSQL cluster | `cluster.ps1 -Action status` | `No problems.` |
| CDC connector | Status command above | `RUNNING`, `RUNNING` |
| ClickHouse | `Invoke-RestMethod https://localhost:8123/ping` | `Ok.` |
| Encryption | `security\clickhouse.ps1`, then `security\backup.ps1` and `restore.ps1 -Check` | All data on the encrypted disk; backup readable |
| Pipeline | Portal, CDC Control Room | All checks green, consumer lag 0 |
| Warehouse | Portal, Portfolio Analytics | Same application count as Manage Loans |

ClickHouse may show more rows than PostgreSQL in its raw tables until it merges old versions; queries with `FINAL`, as the portal uses, return the correct count.

## Security

- Secrets live in `.env`, `security/certs/` and `cdc/connect/connector-secrets.properties`, all ignored by Git.
- Every connection is encrypted with TLS; customer names and phones, the warehouse and backups are encrypted at rest ([docs/ENCRYPTION.md](docs/ENCRYPTION.md)).
- Portal passwords and PostgreSQL passwords follow the same rules ([docs/PASSWORD-POLICY.md](docs/PASSWORD-POLICY.md)).
- Activity, sign-in and loan history records are append-only for the application.
- Infrastructure ports have no authentication and are bound to this computer only.
- Known gaps and production advice are in [docs/SECURITY.md](docs/SECURITY.md).

## Project structure

```text
app/                       Loan portal (FastAPI)
  main.py                  API, sign-in, approvals, audit
  loan_policy.py           Lending controls: lifecycle, separation of duties
  portfolio_analytics.py   Warehouse queries for analytics
  cdc_monitor.py           CDC Control Room checks and events
  activity_alerts.py       Alerts to administrators
  pii.py                   Encryption of customer fields
  serve.py                 HTTPS server and redirect
  static/                  index.html, css/, js/
cdc/                       Debezium connector, Kafka topic script, CDC consumer
database/
  *.sql                    PostgreSQL schema, replication and roles
  password_policy/         PostgreSQL password rules, apply, test and rotate scripts
  cluster/                 Primary and two standbys: compose file and cluster.ps1
security/                  Keys, certificates, TLS and encryption scripts, encrypted backups
etl/                       PostgreSQL to ClickHouse ETL
warehouse/                 ClickHouse schemas and analytical queries
tests/                     Unit tests (pytest)
docs/                      Documentation
docker-compose.yml         Portal, Kafka, Connect, ClickHouse, consumer, tools (project "dlp")
pyproject.toml             Lint, format and test settings
VERSION                    Product version
.github/workflows/ci.yml   Lint, tests and Compose validation on every push
```

## Documentation

| Document | Contents |
|---|---|
| [Demo guide](docs/DEMO.md) | A 15-minute walkthrough of the product |
| [Setup](docs/SETUP.md) | PostgreSQL, CDC and first start |
| [PostgreSQL cluster](docs/POSTGRES-CLUSTER.md) | Primary and standbys, failover, automatic mode, tests |
| [Encryption](docs/ENCRYPTION.md) | TLS, field and disk encryption, keys, encrypted backups |
| [Password policy](docs/PASSWORD-POLICY.md) | Rules, operations, test and rotation scripts |
| [Security](docs/SECURITY.md) | Accounts, roles, controls and known gaps |
| [Loan processing SOP](docs/SOP-LOAN-PROCESSING.md) | Procedure for bank staff |

## Development

```powershell
pip install -r requirements-dev.txt
ruff check .            # lint
ruff format .           # format
pytest -q               # unit tests
```

The same checks run in GitHub Actions on every push. Code style: Python formatted by Ruff (line length 120), PowerShell scripts with approved verbs and `Stop-WithError` on failure, configuration in `.env` files that are never committed.

## Troubleshooting

| Symptom | Cause | Action |
|---|---|---|
| Portal shows `Request failed (500)` or `Database unavailable` | PostgreSQL primary is down | `cluster.ps1 -Action status`; see [POSTGRES-CLUSTER.md](docs/POSTGRES-CLUSTER.md) |
| Saving hangs | No standby confirms commits (manual mode) | Start a standby, see the cluster guide |
| Analytics out of date | ETL not run | Run the ETL, or "Update reporting data" in the portal |
| CDC Control Room shows the connector failed | It lost PostgreSQL during a restart | Restart it in the Control Room, or `cluster.ps1 -Action slots` |
| Account locked | 3 failed sign-ins | Wait 60 minutes, or a Superadmin unlocks it |
| Password reset email missing | Local email only | Open Mailpit at https://localhost:8025 |
| Browser warns about the certificate | Local CA not trusted | See [docs/ENCRYPTION.md](docs/ENCRYPTION.md), setup step 5 |
| `No such image: dlp-postgres:17` | Docker images were cleaned up | `docker build -t dlp-postgres:17 database\password_policy` |
