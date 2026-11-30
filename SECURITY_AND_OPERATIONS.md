# Security and Operations Baseline

## Scope of this improvement

This first hardening stage preserves the existing PostgreSQL OLTP schema, Debezium connector/topic names, ClickHouse schemas, Kafka consumer group, ETL implementation, and hybrid CDC flow. It does not run database migrations or modify existing records.

## Immediate credential actions

The supplied project archive contained a local `.env` file. It has been excluded from this cleaned package. Treat every credential in that archive as exposed and rotate it before using the environment again:

1. Rotate the PostgreSQL application and replication-user passwords using your existing DBA procedure.
2. Rotate the ClickHouse user password.
3. Rotate the CDC demo application password if configured.
4. Recreate `cdc/connect/connector-secrets.properties` locally with the rotated Debezium credentials. Do not commit or share it.
5. Update local `.env` connection strings. URL-encode reserved characters in PostgreSQL URLs.

Never paste credentials into chat, screenshots, Git, issue trackers, or project archives.

## Required local files

- `.env`: copy from `.env.example`, then set real values.
- `cdc/connect/connector-secrets.properties`: create from `cdc/connect/connector-secrets.properties.example` and use the rotated Debezium username/password.

The Docker build context now excludes `.env` and other local secret files through `.dockerignore`.

## API error handling

API responses now return generic database/warehouse/ETL errors. Full diagnostic exceptions are written to application logs. Do not expose those logs publicly; they may contain operational details.

## CDC delivery semantics

The consumer uses at-least-once delivery: it inserts a batch into ClickHouse before synchronously committing Kafka offsets. Transient ClickHouse insert errors are retried with capped exponential backoff. If retries are exhausted, the consumer exits without committing those offsets; Docker restart and Kafka redelivery provide recovery. Duplicate physical rows can occur after a crash between ClickHouse insert and Kafka commit. Continue to use the existing event identity `(topic, partition, offset)` and deduplicate in queries/materialized processing as appropriate.

## Current security limitation

API endpoints require a JWT, but Kafka, Kafka Connect, Kafka UI and Mailpit have no authentication; Compose publishes them, and ClickHouse, on 127.0.0.1 unless `BIND_ADDRESS` is set. Do not expose port 8000 to an untrusted network or use real borrower personal data until authentication, authorization, audit controls, TLS, rate limiting, and privacy controls are implemented and tested. This release is a hardened development/classroom baseline, not a production lending certification.

## Safe deployment

Rebuild only the application or consumer service when their code changes. Do not use `docker compose down -v`, remove persistent volumes, or recreate PostgreSQL/Kafka/ClickHouse storage as part of this improvement. Confirm the Compose project and network/volume ownership before any broader Compose operation.
