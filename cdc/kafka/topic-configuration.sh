#!/usr/bin/env bash
set -euo pipefail
BOOTSTRAP="${BOOTSTRAP_SERVERS:-kafka:9092}"
for topic in \
  loan_oltp.public.customers \
  loan_oltp.public.loan_products \
  loan_oltp.public.loan_applications \
  loan_oltp.public.loan_status_history \
  loan_oltp.public.cdc_demo_events; do
  /opt/kafka/bin/kafka-topics.sh \
    --bootstrap-server "$BOOTSTRAP" \
    --create --if-not-exists \
    --topic "$topic" \
    --partitions 3 \
    --replication-factor 1
 done
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOTSTRAP" --list
