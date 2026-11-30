# Loan DWH CDC Classroom Dashboard — Version 2

This package adds three classroom-focused capabilities to the existing dashboard:

1. **Live Pipeline** — animated pipeline stages with actual checks against ClickHouse, Kafka metadata and Debezium Connect.
2. **CDC Playground** — students can INSERT, UPDATE and DELETE synthetic rows in a dedicated `public.cdc_demo_events` table only.
3. **Event Explorer** — inspect Debezium `before`, `after` and complete event envelope; NULL images are explained correctly.

The dashboard remains read-only against production loan tables. The playground is the only write-capable feature and is restricted in code to `public.cdc_demo_events`.

## Important: safe setup sequence

Do not start the V2 playground until the database table, Debezium publication/connector, and consumer subscription are updated. Existing data and volumes are preserved.

### A. Copy files into the existing project

Copy the `dashboard/`, `database/cdc_demo_playground_setup.sql`, `cdc/consumer.py`, `cdc/postgres-source-v2.json`, and `docker-compose.dashboard.yml` from this package into:

`C:\DataEngineering\loan-data-warehouse-cdc-hybrid\`

Back up the existing `dashboard/app.py` and `cdc/consumer/consumer.py` before replacing them.

### B. Configure two demo credentials

Add these entries to the existing project `.env` file (do not commit or share it):

```dotenv
DEMO_PG_USER=loan_demo_app
DEMO_PG_PASSWORD=REPLACE_WITH_A_LONG_RANDOM_PASSWORD
```

Use the same strong password in the SQL setup script's `CREATE ROLE` statement and `.env`. Do not reuse your PostgreSQL administrator password.

### C. Create the isolated playground table

Run the SQL as a PostgreSQL administrator against `loan_oltp`. Example (adapt the admin username to your environment):

```powershell
Get-Content .\database\cdc_demo_playground_setup.sql -Raw | docker exec -i postgres-lab psql -U postgres -d loan_oltp
```

Before running, replace `REPLACE_WITH_STRONG_DEMO_PASSWORD` in the SQL file with the same password as `DEMO_PG_PASSWORD`.

The SQL creates only `public.cdc_demo_events`, the dedicated `loan_demo_app` role, grants scoped to that table, and adds the table to the existing publication if it exists. It does not alter or delete existing customer/loan data.

### D. Add the demo table to the Debezium connector

The supplied `cdc/postgres-source-v2.json` is the connector configuration with `public.cdc_demo_events` added to `table.include.list`.

Register/update the connector using the existing script after copying the new JSON over the existing `cdc/connect/register-connectors/postgres-source.json` (keep a backup first):

```powershell
Copy-Item .\cdc\postgres-source-v2.json .\cdc\connect\register-connectors\postgres-source.json -Force
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\cdc\register-connector.ps1
```

The database hostname and secret provider settings remain from the existing connector config. Verify:

```powershell
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status | ConvertTo-Json -Depth 8
```

Both connector and task should be `RUNNING`.

### E. Extend the Python consumer subscription

The supplied `cdc/consumer.py` adds `loan_oltp.public.cdc_demo_events` to the topic subscription.

Copy it to the existing consumer source path used by your Compose build (based on this project archive: `cdc/consumer/consumer.py`). Then rebuild only the consumer:

```powershell
Copy-Item .\cdc\consumer.py .\cdc\consumer\consumer.py -Force
docker compose -f docker-compose.cdc.yml up -d --build cdc-consumer
```

Check logs:

```powershell
docker compose -f docker-compose.cdc.yml logs --tail 60 cdc-consumer
```

Look for the subscription list including `loan_oltp.public.cdc_demo_events`.

### F. Build and start dashboard V2

```powershell
docker compose -f docker-compose.cdc.yml -f docker-compose.dashboard.yml up -d --build dashboard
```

Open `http://localhost:8501`.

This starts/builds only the dashboard service in this overlay. The consumer command rebuilds only `cdc-consumer`. Do not run `docker compose down -v`, remove volumes, or recreate the original database services.

## Classroom exercise

1. Open **CDC Playground** and INSERT a synthetic student record.
2. Observe the new `demo_id` returned by PostgreSQL.
3. Open **Live Event Stream** and find the `loan_oltp.public.cdc_demo_events` topic.
4. Open **Event Explorer** and inspect the `c` operation: `before = null`, `after = new row`.
5. UPDATE the same demo record; compare old and new values (`u`).
6. DELETE only that demo record; inspect `d` (`before = deleted row`, `after = null`).

## Monitoring accuracy notes

- Live Pipeline checks ClickHouse connectivity, Debezium REST status and Kafka topic metadata. PostgreSQL source reachability is represented by the configured pipeline stage; it does not independently query PostgreSQL on every refresh.
- Python consumer status is inferred from whether a recent event has landed in ClickHouse. It is not a direct process heartbeat.
- The dashboard polls every 1–30 seconds. It is near-real-time, not WebSocket push.
- Kafka topic health means the topic exists and broker metadata is reachable. Consumer lag is not calculated in this release.
- Playground writes are parameterized and limited to `public.cdc_demo_events`; keep the demo DB role scoped as shown.


## Authentication and authorization (Professional V1.1)
The FastAPI application now requires a JWT bearer token for application data APIs.
See `AUTHENTICATION_AUTHORIZATION.md` for roles, bootstrap configuration, API examples,
and deployment limitations. Configure `JWT_SECRET_KEY`, `APP_BOOTSTRAP_USERNAME`,
`APP_BOOTSTRAP_PASSWORD`, and `APP_BOOTSTRAP_ROLE` in your local `.env` before starting
the application. Copy `.env.example` as a starting point; never commit `.env`.


## Identity management (Professional V1.2)
See `AUTHENTICATION_AUTHORIZATION.md`. FastAPI creates additive PostgreSQL tables `app_users` and `app_auth_audit` on startup and provisions the first ADMIN account from `APP_BOOTSTRAP_USERNAME` and `APP_BOOTSTRAP_PASSWORD`. Existing lending and CDC schemas are not changed.

The **Admin Console** UI is documented in `ADMIN_CONSOLE.md`. It provides user creation, role changes, activation/deactivation, password resets and authentication audit review for ADMIN users.

## Additional submitted UI and CDC dashboard sources

Two additional source snapshots are preserved under `reference/submitted/`. The active FastAPI UI and Streamlit CDC Control Room already integrate their workflows; see `reference/INTEGRATION_NOTES.md` before changing either active implementation. The submitted HTML/Python snapshots are references and should not be deployed as duplicate services.
