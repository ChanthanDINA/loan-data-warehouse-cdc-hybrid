# Student Workbook – Week 7

## Scenario
A digital lender needs a web-based loan application system and analytical warehouse. Build the flow from web form to PostgreSQL OLTP, Python ETL, and ClickHouse OLAP.

## Tasks
1. Submit at least three loans using different products, cities, and amounts.
2. Verify customers and applications in PostgreSQL.
3. Approve one application as a different user from its creator and verify the status history.
4. Run incremental ETL.
5. Verify fact records and status events in ClickHouse.
6. Change a customer's city in PostgreSQL, rerun ETL, and inspect SCD Type 2 history.
7. Run all queries in `warehouse/analytical_queries.sql`.
8. Explain OLTP vs OLAP, partitioning, surrogate keys, and Materialized Views.

## Submission
- Screenshot of submitted loan.
- PostgreSQL query output.
- ClickHouse fact query output.
- SCD Type 2 history output.
- Monthly analytical query output.
- 200–300 word explanation of the data pipeline.

## Marking (100)
- Web application and validation: 15
- PostgreSQL OLTP verification: 15
- Incremental ETL: 20
- SCD Type 2: 20
- Materialized View and OLAP: 20
- Explanation and evidence: 10
