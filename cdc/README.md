# PostgreSQL -> Debezium -> Kafka -> ClickHouse CDC extension

This extension adds CDC to the existing Week 7 loan warehouse without replacing
its PostgreSQL, FastAPI, ClickHouse schema, dashboard, or Python ETL.

## Data path

1. PostgreSQL 17 WAL with logical decoding.
2. Debezium PostgreSQL source connector in Kafka Connect.
3. Five Kafka topics: one for each existing OLTP table plus the CDC playground table.
4. `cdc-consumer` writes the original Debezium event envelope into
   `loan_dw.cdc_events` in ClickHouse.
5. Existing `etl/run_etl.py` remains the business transformation,
   SCD Type 2, fact loading, and reconciliation path during this migration.

The consumer intentionally does not flatten the Debezium envelope. This keeps
`before`, `after`, `op`, source metadata, transaction metadata, and delete
information available for future CDC-driven warehouse transformations.

## Important migration boundary

This first CDC increment implements capture and durable raw landing. The existing
Python ETL still reads PostgreSQL and continues to populate the existing
`dim_*` and `fact_*` tables. Do not run a second transformation into those same
facts until event-level idempotency and replay/backfill rules have been tested.

## Local development limitations

- The Compose Kafka broker is a single-node KRaft development broker with
  replication factor 1. It is not highly available.
- The existing PostgreSQL container is external to this Compose project.
- The connector uses `snapshot.mode=when_needed`: if its replication slot or WAL
  position is lost (for example after a database restore) it takes a new snapshot.
  Changes made while the slot was missing appear as snapshot rows; deletes do not.
- PostgreSQL `wal_level=logical` requires a server restart.
- The Debezium publication is explicitly created by an administrator.
- The connector credentials file is local-only and must not be committed.
- Use synthetic borrower data only in this local lab.
