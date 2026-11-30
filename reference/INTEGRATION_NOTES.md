# Submitted UI and CDC Dashboard Sources

The two files in `reference/submitted/` are preserved copies of the additional source material supplied for this project.

## Active application UI

The active FastAPI frontend remains `app/static/index.html`. It already includes the submitted Digital Loan Application System workflows (new application, manage loans, OLAP analytics), with the V1.3 JWT login/session handling and ADMIN-only Admin Console integrated. The submitted HTML is retained as a reference snapshot only; do not copy it over the active file because it predates the authentication and Admin Console integration.

## Active CDC Control Room

The active Streamlit dashboard remains `dashboard/app.py`, launched through `docker-compose.dashboard.yml` on port 8501. It includes the submitted CDC monitoring functions: Overview, Live Event Stream, Kafka Topics, Connector Health, and Event Explorer. It additionally includes the existing Live Pipeline and CDC Playground pages. The submitted Python file is retained as a reference snapshot only; do not run it as a second dashboard service.

## Architecture and data safety

- Keep the existing FastAPI app, PostgreSQL OLTP, Python ETL, ClickHouse OLAP, Kafka, Debezium, CDC consumer, and Streamlit dashboard.
- Do not replace the Python ETL with CDC.
- Do not create duplicate dashboard containers or expose another service on port 8501.
- Do not delete or recreate existing Docker networks or persistent volumes.
- The reference HTML does not contain the V1.3 login and Admin Console integration; the active HTML does.
