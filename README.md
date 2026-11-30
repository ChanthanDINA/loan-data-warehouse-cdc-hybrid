# Loan Data Warehouse

A digital lending platform with a loan portal, an analytical warehouse and real-time change data capture (CDC).

```text
Loan portal ──> PostgreSQL ──> Python ETL ─────────────────────> ClickHouse (dim_*, fact_*)
 (FastAPI)        (OLTP)  └──> Debezium ──> Kafka ──> consumer ─> ClickHouse (cdc_events)
                                                                      │
                                         Portal: Portfolio Analytics, CDC Control Room
```

The ETL owns the warehouse dimensions and facts. CDC lands raw events only, so do not point a second writer at `dim_*` or `fact_*`.

## Services

| Service | URL | Notes |
|---|---|---|
| Loan portal and API | http://localhost:8000 | Includes the CDC Control Room; API docs at `/docs` |
| Streamlit dashboard | http://localhost:8501 | Replaced by the portal page; no sign-in |
| Kafka UI | http://localhost:8088 | |
| Kafka Connect | http://localhost:8083 | |
| Mailpit | http://localhost:8025 | Local inbox for password reset emails |
| ClickHouse | http://localhost:8123 | |
| PostgreSQL | `postgres-lab` | External container, not managed by this project |

## Start

First-time setup is in [docs/SETUP.md](docs/SETUP.md). After that:

```powershell
docker compose up -d
docker compose ps
```

Rebuild one service after changing its code:

```powershell
docker compose up -d --build --no-deps app
docker compose up -d --build --no-deps dashboard
docker compose up -d --build --no-deps cdc-consumer
```

Stop with `docker compose down`. Never add `-v`: it deletes the Kafka and ClickHouse data.

## Everyday commands

```powershell
# Update the warehouse (same as "Update reporting data" in the portal)
docker compose exec app python etl/run_etl.py

# Logs
docker compose logs --tail 100 app

# Connector status: connector and task should both be RUNNING
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status | ConvertTo-Json -Depth 8

# Back up PostgreSQL
docker exec postgres-lab pg_dump -U postgres -Fc -f /tmp/loan_oltp.dump loan_oltp
docker cp postgres-lab:/tmp/loan_oltp.dump .\backups\
```

## Project structure

```text
app/            FastAPI portal
  main.py                 API, sign-in and approvals
  loan_policy.py          Lending controls (lifecycle, separation of duties)
  portfolio_analytics.py  Warehouse queries
  cdc_monitor.py          CDC Control Room checks and events
  static/                 index.html, css/ and js/
cdc/            Debezium connector, topic script and Kafka consumer
dashboard/      Earlier Streamlit dashboard
database/       PostgreSQL setup scripts and password policy
etl/            PostgreSQL to ClickHouse ETL
warehouse/      ClickHouse schemas and analytical queries
docs/           Documentation
docker-compose.yml
```

## Documentation

- [Setup](docs/SETUP.md): PostgreSQL, CDC and first start
- [Security](docs/SECURITY.md): accounts, roles, controls and known gaps
- [PostgreSQL password policy](docs/PASSWORD-POLICY.md): rules, operations and test script
- [Loan processing SOP](docs/SOP-LOAN-PROCESSING.md): procedure for bank staff
- [Student lab](docs/STUDENT_LAB.md): classroom exercise

Use synthetic customer data only.
