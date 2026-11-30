# Loan Data Warehouse — Real-Time CDC Dashboard

A read-only Streamlit dashboard for the existing PostgreSQL → Debezium → Kafka → Python CDC consumer → ClickHouse pipeline.

## Features

- Overview KPIs: total, snapshot, insert, update and delete events
- Event operation and source-topic charts
- Recent ingestion activity
- Live event stream with topic/operation filters and CSV export
- Kafka broker/topic availability checks
- Debezium connector/task status from Kafka Connect REST API
- Event explorer showing Debezium `before`, `after`, and full envelope JSON
- Auto-refresh (1–30 seconds)

## Install into the existing project

Copy the `dashboard` directory and `docker-compose.dashboard.yml` into the root of:

`C:\DataEngineering\loan-data-warehouse-cdc-hybrid\`

Do not replace the existing `docker-compose.yml`, `docker-compose.cdc.yml`, `.env`, databases, or volumes.

The existing project `.env` must already define:
- `CLICKHOUSE_USER`
- `CLICKHOUSE_PASSWORD`
- `CLICKHOUSE_DATABASE` (normally `loan_dw`)

Do not put credentials into this README or commit your `.env`.

## Build and start

From PowerShell, in the project root:

```powershell
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml up -d --build dashboard
```

Open:

`http://localhost:8501`

This command builds/starts only the `dashboard` service. It reuses the existing Kafka, Connect, and ClickHouse containers and named volumes. It does not run `down`, remove volumes, or recreate the existing PostgreSQL/ClickHouse services.

## Logs and operations

```powershell
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml ps
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml logs --tail 100 dashboard
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml restart dashboard
```

Stop only the dashboard:

```powershell
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml stop dashboard
```

## Important notes

- Dashboard queries the current raw table schema: `loan_dw.cdc_events` and `loan_dw.v_cdc_events`.
- The current table fields are `event_id`, `topic`, `kafka_partition`, `kafka_offset`, `message_key`, `payload`, `operation`, `source_ts_ms`, `kafka_timestamp`, `ingested_at`.
- `r` = snapshot read, `c` = insert, `u` = update, `d` = delete.
- The dashboard uses polling/auto-refresh, not WebSocket push.
- Consumer process health is inferred indirectly from event arrivals; this version intentionally avoids Docker socket access.
- The dashboard is read-only. It does not change OLTP data, Kafka offsets, or the existing ETL.
