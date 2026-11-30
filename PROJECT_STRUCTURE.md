# Project Structure

```text
loan-data-warehouse/
├── app/                         # Existing FastAPI app and frontend (preserved)
├── database/
│   ├── oltp_schema.sql          # Existing PostgreSQL source schema
│   ├── cdc_postgres_wal_settings.sql
│   └── cdc_replication_setup.sql
├── etl/
│   └── run_etl.py               # Existing Python transformations/reconciliation
├── cdc/
│   ├── connect/                 # Debezium Connect worker and source connector
│   ├── kafka/                   # Topic creation script
│   ├── consumer/                # Kafka-to-ClickHouse raw landing consumer
│   ├── register-connector.ps1
│   └── README.md
├── warehouse/
│   ├── dw_schema.sql            # Existing ClickHouse dimensions/facts/MV
│   ├── analytical_queries.sql   # Existing analytical queries
│   └── cdc/cdc_raw_schema.sql   # New raw Debezium event landing table
├── CDC_IMPLEMENTATION.md        # Step-by-step migration runbook
├── docker-compose.yml           # Existing app/ClickHouse plus Kafka/Connect/UI/consumer
├── .env.example
└── README.md
```

## Configuration ownership

- `.env`: existing local credentials and connection strings; never commit.
- `cdc/connect/connector-secrets.properties`: Debezium replication credentials; create locally from the example and never commit.
- `docker-compose.yml`: service definitions, health checks, persistent volumes and networks.
- `database/oltp_schema.sql`: existing PostgreSQL source schema.
- `database/cdc_postgres_wal_settings.sql`: logical replication server settings (restart required).
- `database/cdc_replication_setup.sql`: replication role grants and publication.
- `warehouse/dw_schema.sql`: existing ClickHouse target model.
- `warehouse/cdc/cdc_raw_schema.sql`: raw CDC event landing schema.
- `etl/run_etl.py`: existing business transformations; retained during hybrid migration.
