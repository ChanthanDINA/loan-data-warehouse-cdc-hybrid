# Professionalization Roadmap

## Stage 1 — Baseline hardening (included)
- Remove local `.env` and connector secret files from the distributable archive.
- Exclude secrets and local artifacts from Docker build context.
- Remove application database-password fallbacks.
- Return sanitized API errors and retain detailed diagnostics in logs.
- Add bounded retry/backoff to ClickHouse CDC batch inserts while preserving commit-after-insert semantics.
- Document credential rotation, delivery guarantees, and current limitations.

## Stage 2 — API security and application structure
- Introduce authentication and role-based authorization for loan writes, status changes, and ETL execution.
- Add audit identity propagation and immutable audit records.
- Split routes, schemas, services, database dependencies, and configuration into modules without changing endpoint contracts.
- Add request IDs, structured JSON logs, rate limiting, and consistent error response schemas.
- Add unit and integration tests for loan lifecycle and authorization.

## Stage 3 — CDC and warehouse reliability
- Add consumer lag, batch latency, retry, and failure metrics.
- Add an explicit dead-letter/quarantine policy for malformed or unsupported events.
- Add automated source-to-warehouse reconciliation and replay runbooks.
- Verify ClickHouse deduplication semantics and retention policy against the actual table engine and query patterns.
- Test ETL restartability, watermarks, SCD Type 2 boundaries, and duplicate replay.

## Stage 4 — Deployment and operations
- Pin all container images to tested versions/digests and establish an update cadence.
- Separate development, classroom, and production configuration.
- Add non-root users, read-only filesystems, resource limits, and network segmentation where compatible.
- Add backup/restore drills for PostgreSQL, Kafka metadata/data, and ClickHouse.
- Add CI checks: formatting, linting, tests, dependency scanning, image scanning, and build verification.

## Acceptance criteria
- Existing PostgreSQL schema/data, Kafka topics/offsets, ClickHouse data, and CDC connector identity remain intact.
- Loan create/list/status workflows pass integration tests.
- Consumer crash/restart tests demonstrate no offset commit before successful ClickHouse insert.
- Unauthorized users cannot invoke privileged API actions before production exposure.
- Backup restoration and reconciliation are demonstrated, not merely documented.
