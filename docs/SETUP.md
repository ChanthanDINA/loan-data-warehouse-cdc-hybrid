# Setup

Run every command in PowerShell from the project root. If `dlp-postgres-primary` asks for a local password, set it for the session with `$env:PGPASSWORD = Read-Host` and add `-e PGPASSWORD` after `docker exec` or `docker exec -i`. PostgreSQL runs in the existing `dlp-postgres-primary` container; do not add another PostgreSQL service.

## 1. PostgreSQL

On a new computer, create the server folder first: copy `database/cluster/compose.server.yaml` to `C:\DataEngineering\postgres-cluster\compose.yaml`, put `POSTGRES_PASSWORD=<a strong password>` in a `.env` beside it, and run `docker compose up -d` there. Then apply the password policy (`database/password_policy/apply.ps1`) and the cluster (`database/cluster/cluster.ps1 -Action enable`).


Create the login and database (skip what already exists):

```powershell
docker exec -it dlp-postgres-primary psql -U postgres -d postgres
```

```sql
CREATE USER etl_user WITH LOGIN;
ALTER ROLE etl_user PASSWORD 'choose-a-strong-password' VALID UNTIL 'infinity';
CREATE DATABASE loan_oltp OWNER etl_user;
\q
```

Apply the schema. The portal creates its own `app_*` tables at startup; `database/identity_management_setup.sql` holds the same tables for DBA review.

```powershell
Get-Content .\database\oltp_schema.sql -Raw | docker exec -i dlp-postgres-primary psql -U postgres -d loan_oltp
docker exec dlp-postgres-primary psql -U etl_user -d loan_oltp -c "SELECT * FROM loan_products"
```

`dlp-postgres-primary` must be attached to the Docker network `dlp-database`.

## 2. Logical replication

```powershell
Get-Content .\database\cdc_postgres_wal_settings.sql -Raw | docker exec -i dlp-postgres-primary psql -U postgres -d postgres
docker restart dlp-postgres-primary
docker exec dlp-postgres-primary psql -U postgres -c "SHOW wal_level"
```

`wal_level` must be `logical`. If it is not, a startup argument overrides it: add `-c wal_level=logical -c max_replication_slots=10 -c max_wal_senders=10` to the container's existing command, keeping its volumes and networks.

Create the replication role and publication, then set the role's password:

```powershell
Get-Content .\database\cdc_replication_setup.sql -Raw | docker exec -i dlp-postgres-primary psql -U postgres -d loan_oltp
docker exec -it dlp-postgres-primary psql -U postgres -d loan_oltp -c "ALTER ROLE debezium_user PASSWORD 'choose-a-strong-password' VALID UNTIL 'infinity'"
```

Do not use `\password`: the password policy refuses it, because it sends a pre-hashed password that cannot be checked. `VALID UNTIL 'infinity'` keeps a service password from expiring after 60 days.

## 3. CDC live demo table

Replace `REPLACE_WITH_STRONG_DEMO_PASSWORD` in `database/cdc_demo_setup.sql` with the value you will use for `DEMO_PG_PASSWORD`, run it, then restore the placeholder:

```powershell
Get-Content .\database\cdc_demo_setup.sql -Raw | docker exec -i dlp-postgres-primary psql -U postgres -d loan_oltp
```

It creates only `public.cdc_demo_events` and a role limited to that table.

## 4. Local secrets

```powershell
Copy-Item .env.example .env
Copy-Item .\cdc\connect\connector-secrets.properties.example .\cdc\connect\connector-secrets.properties
python -c "import secrets; print(secrets.token_urlsafe(48))"   # JWT_SECRET_KEY
```

Fill in both files. URL-encode special characters in the PostgreSQL URLs. Never commit either file.

## 5. Start

```powershell
docker network create dlp-database   # only if it does not exist
docker compose up -d --build
docker compose ps
```

On the first start the portal creates a Superadmin from `APP_BOOTSTRAP_USERNAME` and `APP_BOOTSTRAP_PASSWORD`. Changing that password later in `.env` does not change the account.

ClickHouse runs its schema scripts only when its volume is empty. For an existing volume:

```powershell
Get-Content .\warehouse\dw_schema.sql -Raw | docker compose exec -T clickhouse sh -c 'clickhouse-client --user $CLICKHOUSE_USER --password $CLICKHOUSE_PASSWORD --multiquery'
Get-Content .\warehouse\cdc\cdc_raw_schema.sql -Raw | docker compose exec -T clickhouse sh -c 'clickhouse-client --user $CLICKHOUSE_USER --password $CLICKHOUSE_PASSWORD --multiquery'
```

## 6. Topics and connector

```powershell
docker compose exec kafka bash /opt/dlp/kafka-scripts/topic-configuration.sh
powershell -NoProfile -ExecutionPolicy Bypass -File .\cdc\register-connector.ps1
Invoke-RestMethod http://localhost:8083/connectors/loan-oltp-postgres-source/status | ConvertTo-Json -Depth 8
```

## 7. Verify

1. Sign in at https://localhost:8443 and submit a loan.
2. Select **Update reporting data** in Portfolio Analytics.
3. In the portal, open **CDC Control Room** as an Administrator or Demo User. All five stages should say Working. In **Live demo**, insert, update and delete a record and watch it reach the warehouse. `r` is a snapshot read, `c` insert, `u` update, `d` delete; a delete is followed by a tombstone.

## 8. Password policy for PostgreSQL (optional)

See [POSTGRES-CLUSTER.md](POSTGRES-CLUSTER.md) to keep two standby copies of the server.

See [PASSWORD-POLICY.md](PASSWORD-POLICY.md): rules, operations, notes and the test script.

## How CDC behaves

- The consumer commits Kafka offsets only after ClickHouse accepts the batch (at-least-once). Query `v_cdc_events` or use `FINAL` to remove duplicates.
- `snapshot.mode=when_needed`: if the replication slot or WAL position is lost, for example after a restore, Debezium takes a new snapshot. Changes made meanwhile appear as snapshot rows; deletes do not.
- The Control Room checks the replication slot, connector, Kafka, consumer lag and ClickHouse directly, every 5 seconds while open.
- **WAL held** is the log PostgreSQL keeps until Debezium confirms it. On a shared server it grows while no captured table changes and shrinks with the next change. It turns to Attention above 512 MB.
- Kafka is a single broker with replication factor 1.

## Troubleshooting

| Symptom | Check |
|---|---|
| Connect cannot reach PostgreSQL | `dlp-postgres-primary` is on `dlp-database` |
| Connector task FAILED | `docker compose logs connect`; the status call shows the cause |
| Replication permission denied | `debezium_user` has LOGIN, REPLICATION and SELECT on every published table |
| Publication missing | Run `database/cdc_replication_setup.sql` |
| No events in ClickHouse | Task status, then topics in Kafka UI, then `docker compose logs cdc-consumer` |
| ETL says another run is in progress | Wait; only one run is allowed at a time |
