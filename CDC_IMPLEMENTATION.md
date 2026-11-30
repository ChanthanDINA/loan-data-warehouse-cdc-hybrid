# CDC implementation runbook — existing loan-data-warehouse

## 0. What changes and what stays unchanged

**Added:** Apache Kafka (KRaft), Debezium Kafka Connect, Kafka UI, a Python
Kafka-to-ClickHouse raw landing consumer, PostgreSQL replication setup SQL,
Kafka topic/connector configuration, and a ClickHouse raw CDC event table.

**Preserved:** the external `postgres-lab` PostgreSQL 17.11 instance, `loan_oltp`
database, FastAPI app, existing ClickHouse database and volume, all current
warehouse facts/dimensions, the dashboard, and `etl/run_etl.py`.

The CDC consumer only lands raw events. The current Python ETL remains active
for business transformations and reconciliation. This avoids two independent
writers changing the same fact/dimension tables during the first migration step.

## 1. Back up before changing infrastructure

From PowerShell in the project root:

```powershell
# Back up the source database (adjust admin username if different)
docker exec postgres-lab pg_dump -U postgres -d loan_oltp -Fc -f /tmp/loan_oltp_before_cdc.dump
docker cp postgres-lab:/tmp/loan_oltp_before_cdc.dump .\loan_oltp_before_cdc.dump

# Back up ClickHouse data using its native backup mechanism or stop the service
# and take a volume/filesystem snapshot appropriate to your Docker Desktop setup.
# At minimum, record current row counts before migration:
docker exec postgres-lab psql -U etl_user -d loan_oltp -c "SELECT 'customers',count(*) FROM customers UNION ALL SELECT 'loan_products',count(*) FROM loan_products UNION ALL SELECT 'loan_applications',count(*) FROM loan_applications UNION ALL SELECT 'loan_status_history',count(*) FROM loan_status_history;"
```

Do not run `docker compose down -v`. It deletes named project volumes.
Do not remove/recreate `postgres-lab` as part of this project change.

## 2. Check the existing PostgreSQL container

```powershell
docker inspect postgres-lab --format '{{json .Config.Cmd}}'
docker inspect postgres-lab --format '{{json .Mounts}}'
docker exec postgres-lab psql -U postgres -d postgres -c "SHOW config_file; SHOW data_directory; SHOW wal_level; SHOW max_replication_slots; SHOW max_wal_senders;"
```

Confirm the data directory is on a persistent Docker volume/bind mount. Keep a
record of its current startup command and mounts before any container recreation.

## 3. Enable logical replication on PostgreSQL

`wal_level` cannot be changed by SQL without a restart. Run the supplied settings
as the PostgreSQL administrator:

```powershell
Get-Content .\database\cdc_postgres_wal_settings.sql -Raw | docker exec -i postgres-lab psql -U postgres -d postgres
```

Restart the existing container (this does not delete its volume):

```powershell
docker restart postgres-lab
```

If the existing container's startup arguments override `postgresql.auto.conf`,
update the original PostgreSQL Compose/service configuration instead, adding
these server parameters to its existing `postgres` command while preserving
all current mounts, environment variables, networks, and ports:

```text
-c wal_level=logical
-c max_replication_slots=10
-c max_wal_senders=10
-c wal_sender_timeout=60s
```

Do not recreate the container from a generic image/command without first
preserving its current volume and configuration.

Verify:

```powershell
docker exec postgres-lab psql -U postgres -d postgres -c "SHOW wal_level; SHOW max_replication_slots; SHOW max_wal_senders;"
```

Expected: `logical`, `10`, `10` (or values at least as high as the requirements).

## 4. Create the Debezium replication role and publication

Set the password interactively so it is not stored in shell history:

```powershell
docker exec -it postgres-lab psql -U postgres -d loan_oltp
```

Inside `psql`:

```sql
\password debezium_user
\q
```

If the role does not yet exist, the following SQL creates it without setting a
password. Then execute the grants/publication script:

```powershell
Get-Content .\database\cdc_replication_setup.sql -Raw | docker exec -i postgres-lab psql -U postgres -d loan_oltp
```

If `\password` was run before creating the role, first run the setup SQL, then
run `\password debezium_user` in psql.

Verify role and publication:

```powershell
docker exec postgres-lab psql -U postgres -d loan_oltp -c "SELECT rolname,rolreplication FROM pg_roles WHERE rolname='debezium_user';"
docker exec postgres-lab psql -U postgres -d loan_oltp -c "SELECT pubname,puballtables FROM pg_publication WHERE pubname='loan_dw_publication';"
docker exec postgres-lab psql -U postgres -d loan_oltp -c "SELECT schemaname,tablename FROM pg_publication_tables WHERE pubname='loan_dw_publication' ORDER BY tablename;"
```

Expected publication tables: `customers`, `loan_products`, `loan_applications`,
`loan_status_history`. These four tables already have primary keys, so the
PostgreSQL default replica identity is sufficient.

## 5. Prepare local connector credentials

```powershell
Copy-Item .\cdc\connect\connector-secrets.properties.example .\cdc\connect\connector-secrets.properties
notepad .\cdc\connect\connector-secrets.properties
```

Set the same username and password created in PostgreSQL. The actual file is
excluded from Git. Do not paste credentials into the connector JSON.

## 6. Update the project environment

If this project already has a working `.env`, preserve its existing values.
Only add these optional values if they are not already present:

```dotenv
CDC_BATCH_SIZE=300
CDC_FLUSH_SECONDS=1.0
```

Do not overwrite the existing PostgreSQL DSN or ClickHouse password. Confirm
`.env` remains ignored by Git.

## 7. Validate Compose and start the added services

```powershell
docker compose config
docker compose up --build -d
docker compose ps
```

This keeps the existing named ClickHouse volume `week7-clickhouse-data` and
adds a separate Kafka volume `week7-kafka-data`. It does not create or replace
PostgreSQL.

Service endpoints:

- Existing FastAPI: http://localhost:8000
- Kafka Connect REST: http://localhost:8083
- Kafka UI: http://localhost:8088
- Kafka broker from Windows host tools: `localhost:29092`
- Kafka broker from project containers: `kafka:9092`

Check logs:

```powershell
docker compose logs --tail 100 kafka connect clickhouse cdc-consumer
```

## 8. Create the four Kafka topics

```powershell
docker exec week7-kafka bash /opt/loan-cdc-scripts/topic-configuration.sh
```

Verify:

```powershell
docker exec week7-kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list
```

Expected topics:

- `loan_oltp.public.customers`
- `loan_oltp.public.loan_products`
- `loan_oltp.public.loan_applications`
- `loan_oltp.public.loan_status_history`

## 9. Create the ClickHouse raw CDC table

The SQL file is mounted as a ClickHouse init script for a fresh data directory.
Because this project already has a persistent ClickHouse volume, its init scripts
will not automatically rerun. Apply the schema explicitly:

```powershell
Get-Content .\warehouse\cdc\cdc_raw_schema.sql -Raw | docker exec -i week7-clickhouse clickhouse-client --user loan_user --password YOUR_CLICKHOUSE_PASSWORD --multiquery
```

Verify:

```powershell
docker exec week7-clickhouse clickhouse-client --user loan_user --password YOUR_CLICKHOUSE_PASSWORD --query "DESCRIBE TABLE loan_dw.cdc_events"
```

## 10. Register the Debezium PostgreSQL connector

Make sure Kafka Connect is healthy and the credentials file exists. Then:

```powershell
.\cdc\register-connector.ps1
```

Inspect connector status:

```powershell
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status | ConvertTo-Json -Depth 10
```

Expected connector state: `RUNNING`; task state should also become `RUNNING`.
The initial snapshot reads the existing four tables, then Debezium streams new
WAL changes. Allow time for the initial snapshot to finish.

## 11. Verify CDC end-to-end

Create a synthetic test record using your existing FastAPI application, or use
an existing test customer update. Example SQL (use a known synthetic test row):

```sql
UPDATE customers
SET city = city || ' CDC_TEST', updated_at = NOW()
WHERE customer_id = 1;
```

Check Kafka topic messages in Kafka UI at http://localhost:8088.
Then inspect ClickHouse:

```powershell
docker exec week7-clickhouse clickhouse-client --user loan_user --password YOUR_CLICKHOUSE_PASSWORD --query "SELECT topic,operation,count() FROM loan_dw.cdc_events FINAL GROUP BY topic,operation ORDER BY topic,operation"

docker exec week7-clickhouse clickhouse-client --user loan_user --password YOUR_CLICKHOUSE_PASSWORD --query "SELECT topic,kafka_partition,kafka_offset,operation,payload FROM loan_dw.cdc_events FINAL ORDER BY ingested_at DESC LIMIT 10"
```

The consumer stores the Debezium envelope as JSON in `payload`; inspect its
`op`, `before`, `after`, and `source` members. Operations include `r` (snapshot
read), `c` (insert), `u` (update), and `d` (delete). A delete may also be followed
by a Kafka tombstone (null value).

## 12. Keep the existing Python ETL as the hybrid transformation path

The existing ETL is intentionally unchanged:

```powershell
docker compose exec app python etl/run_etl.py
```

It continues to populate `dim_customer`, `dim_product`,
`fact_loan_application`, `fact_loan_application_created`,
`fact_loan_status_event`, and the monthly summary. Continue using it while
comparing source and warehouse counts and business KPIs.

**Do not yet point a second consumer at these same fact/dimension tables.** The
next engineering increment should implement event-driven Python transformations
from `cdc_events` with durable per-topic/partition offsets, replay handling,
late-arriving dimension logic, SCD Type 2 versioning, and reconciliation. Only
after those tests pass should the current scheduled/on-demand source-query ETL
be disabled.

## 13. Useful operations

```powershell
# Connector status
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status

# List topics
docker exec week7-kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list

# Consumer logs
docker compose logs -f cdc-consumer

# Stop services while preserving all named volumes
docker compose down

# Start again
docker compose up -d
```

Never use `docker compose down -v` for routine stopping. It deletes the named
Kafka and ClickHouse data volumes.

## 14. Troubleshooting

- **Connect cannot reach PostgreSQL:** verify `postgres-lab` is attached to
  external network `postgres-db_default` with alias `postgres` and that Connect
  joins that network.
- **`wal_level` is not `logical`:** inspect PostgreSQL startup arguments; a
  command-line `-c` setting can override `ALTER SYSTEM`. Restart using the
  original service configuration with the required parameters.
- **Replication permission denied:** verify the role has `LOGIN REPLICATION`,
  SELECT on all four tables, and the publication contains all four tables.
- **Connector says publication missing:** create `loan_dw_publication` using
  `database/cdc_replication_setup.sql`; connector config has auto-create disabled.
- **No events in ClickHouse:** check connector task status, topic messages,
  ClickHouse table existence, and `docker compose logs cdc-consumer`.
- **Initial snapshot appears slow:** inspect Connect task logs; snapshot duration
  depends on source row counts and database load.
