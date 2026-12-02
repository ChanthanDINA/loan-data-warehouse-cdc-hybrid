# Digital Loan Portal and Data Warehouse

A training platform for digital lending: a web portal where bank staff process loan applications under maker-checker controls, a PostgreSQL database protected by a three-node cluster, an analytical warehouse in ClickHouse, and real-time change data capture (CDC) with Debezium and Kafka.

> Use synthetic customer data only. This project is for training and demonstration, not production banking.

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

## Architecture

```text
                         Browser
                            |
                  Loan portal and API (FastAPI, :8000)
                            |
         +------------------+------------------------------+
         |                                                 |
   PostgreSQL cluster (OLTP)                        ClickHouse (warehouse)
   postgres-lab       primary   :5432                 dim_*, fact_*  <--- Python ETL
   postgres-standby1  standby   :5433                 cdc_events     <--- CDC consumer
   postgres-standby2  standby   :5434                                       ^
         |                                                                  |
         +--> Debezium (Kafka Connect) --> Kafka --------------------------+
```

- The ETL owns the warehouse dimensions and facts. CDC lands raw events only, so never point a second writer at `dim_*` or `fact_*`.
- Applications always connect to `postgres-lab`. After a failover a standby takes that name, so no application changes.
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

| Service | Address | Purpose |
|---|---|---|
| Loan portal | http://localhost:8000 | Portal and API; API reference at `/docs` |
| PostgreSQL primary | `localhost:5432` | Reads and writes |
| PostgreSQL standbys | `localhost:5433`, `localhost:5434` | Read only, same accounts |
| ClickHouse | http://localhost:8123 | Warehouse |
| Kafka Connect | http://localhost:8083 | Debezium connector API |
| Kafka UI | http://localhost:8088 | Topics and messages |
| Mailpit | http://localhost:8025 | Inbox for password reset emails |

Everything except the portal listens on this computer only. PostgreSQL is managed separately, in `C:\DataEngineering\b. postgres-db`, because Airflow and other projects share it.

## Getting started

### Requirements

- Windows with Docker Desktop
- PowerShell 5.1 or later
- About 6 GB of free memory for all containers

### First setup

Follow [docs/SETUP.md](docs/SETUP.md). In short:

1. Create the `loan_oltp` database and the `etl_user` account in PostgreSQL.
2. Copy `.env.example` to `.env` and fill in every value. Never commit `.env`.
3. Enable logical replication and register the Debezium connector.
4. Start the stack and run the first ETL load.

### Start and stop

```powershell
docker compose up -d          # start
docker compose ps             # check
docker compose down           # stop (never add -v: it deletes Kafka and ClickHouse data)
```

Rebuild one service after changing its code:

```powershell
docker compose up -d --build --no-deps app
docker compose up -d --build --no-deps cdc-consumer
```

Then sign in at http://localhost:8000 with the account set in `APP_BOOTSTRAP_USERNAME`. Every new account must change its password at first sign-in.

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
| Training User | Practise submitting applications |

Procedures for staff are in [docs/SOP-LOAN-PROCESSING.md](docs/SOP-LOAN-PROCESSING.md).

### Everyday commands

```powershell
# Update the warehouse (same as "Update reporting data" in the portal)
docker compose exec app python etl/run_etl.py

# Logs
docker compose logs --tail 100 app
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

The cluster protects against a failed node, not against deleted data or a lost computer. Back up regularly and keep copies on another device.

```powershell
$env:PGPASSWORD = Read-Host 'postgres password'
docker exec -e PGPASSWORD postgres-lab pg_dump -U postgres -Fc -f /tmp/loan_oltp.dump loan_oltp
docker cp postgres-lab:/tmp/loan_oltp.dump ".\backups\loan_oltp_$(Get-Date -Format yyyyMMdd_HHmm).dump"
docker exec postgres-lab rm /tmp/loan_oltp.dump
Remove-Item Env:PGPASSWORD
```

`backups/` is ignored by Git. Backups contain customer data and password hashes: store them safely.

## Health check

Run these after a restart or a change. Each line should match the expected result.

| Check | Command | Expected |
|---|---|---|
| Containers | `docker compose ps` and `docker ps --filter name=postgres` | All `Up`, health `healthy` where shown |
| Portal | `Invoke-RestMethod http://localhost:8000/health` | `status: ok` |
| PostgreSQL cluster | `cluster.ps1 -Action status` | `No problems.` |
| CDC connector | Status command above | `RUNNING`, `RUNNING` |
| ClickHouse | `Invoke-RestMethod http://localhost:8123/ping` | `Ok.` |
| Pipeline | Portal, CDC Control Room | All checks green, consumer lag 0 |
| Warehouse | Portal, Portfolio Analytics | Same application count as Manage Loans |

ClickHouse may show more rows than PostgreSQL in its raw tables until it merges old versions; queries with `FINAL`, as the portal uses, return the correct count.

## Security

- Secrets live in `.env` and `cdc/connect/connector-secrets.properties`, both ignored by Git.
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
  static/                  index.html, css/, js/
cdc/                       Debezium connector, Kafka topic script, CDC consumer
database/
  *.sql                    PostgreSQL schema, replication and roles
  password_policy/         PostgreSQL password rules, apply, test and rotate scripts
  cluster/                 Primary and two standbys: compose file and cluster.ps1
etl/                       PostgreSQL to ClickHouse ETL
warehouse/                 ClickHouse schemas and analytical queries
docs/                      Documentation
docker-compose.yml         Portal, Kafka, Connect, ClickHouse, consumer, tools
```

## Documentation

| Document | Contents |
|---|---|
| [Setup](docs/SETUP.md) | PostgreSQL, CDC and first start |
| [PostgreSQL cluster](docs/POSTGRES-CLUSTER.md) | Primary and standbys, failover, automatic mode, tests |
| [Password policy](docs/PASSWORD-POLICY.md) | Rules, operations, test and rotation scripts |
| [Security](docs/SECURITY.md) | Accounts, roles, controls and known gaps |
| [Loan processing SOP](docs/SOP-LOAN-PROCESSING.md) | Procedure for bank staff |
| [Student lab](docs/STUDENT_LAB.md) | Classroom exercise |

## Troubleshooting

| Symptom | Cause | Action |
|---|---|---|
| Portal shows `Request failed (500)` or `Database unavailable` | PostgreSQL primary is down | `cluster.ps1 -Action status`; see [POSTGRES-CLUSTER.md](docs/POSTGRES-CLUSTER.md) |
| Saving hangs | No standby confirms commits (manual mode) | Start a standby, see the cluster guide |
| Analytics out of date | ETL not run | Run the ETL, or "Update reporting data" in the portal |
| CDC Control Room shows the connector failed | It lost PostgreSQL during a restart | Restart it in the Control Room, or `cluster.ps1 -Action slots` |
| Account locked | 3 failed sign-ins | Wait 60 minutes, or a Superadmin unlocks it |
| Password reset email missing | Local email only | Open Mailpit at http://localhost:8025 |
| `No such image: postgres-lab-policy:17` | Docker images were cleaned up | `docker build -t postgres-lab-policy:17 database\password_policy` |
