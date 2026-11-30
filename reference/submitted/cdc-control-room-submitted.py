import json
import os
from datetime import datetime, timezone

import clickhouse_connect
import pandas as pd
import requests
import streamlit as st
import plotly.express as px
from streamlit_autorefresh import st_autorefresh
from confluent_kafka import Consumer, KafkaException

st.set_page_config(
    page_title="Loan DWH | CDC Live Monitor",
    page_icon="⚡",
    layout="wide",
    initial_sidebar_state="expanded",
)

# ---------- Configuration ----------
CH_HOST = os.getenv("CLICKHOUSE_HOST", "week7-clickhouse")
CH_PORT = int(os.getenv("CLICKHOUSE_PORT", "8123"))
CH_USER = os.getenv("CLICKHOUSE_USER", "loan_user")
CH_PASSWORD = os.getenv("CLICKHOUSE_PASSWORD", "")
CH_DATABASE = os.getenv("CLICKHOUSE_DATABASE", "loan_dw")
KAFKA_BOOTSTRAP = os.getenv("KAFKA_BOOTSTRAP_SERVERS", "kafka:9092")
KAFKA_GROUP = os.getenv("KAFKA_GROUP_ID", "loan-dw-clickhouse-raw-v1")
CONNECT_URL = os.getenv("DEBEZIUM_CONNECT_URL", "http://connect:8083")
EVENT_TABLE = os.getenv("CDC_EVENT_TABLE", "cdc_events")
TOPICS = [
    "loan_oltp.public.customers",
    "loan_oltp.public.loan_products",
    "loan_oltp.public.loan_applications",
    "loan_oltp.public.loan_status_history",
]

st.markdown("""
<style>
:root {
  --ink: #172033;
  --muted: #64748b;
  --line: #e2e8f0;
  --surface: #ffffff;
  --canvas: #f5f7fb;
  --accent: #2563eb;
}
.stApp { background: var(--canvas); color: var(--ink); }
.block-container { max-width: 1500px; padding-top: 2rem; padding-bottom: 2.5rem; }
h1 { color: #111827; font-size: 2.15rem !important; font-weight: 750 !important; letter-spacing: -0.035em; }
h2, h3 { color: #172033; font-weight: 700 !important; letter-spacing: -0.02em; }
[data-testid="stHeader"] { background: rgba(245,247,251,.92); }
[data-testid="stSidebar"] { background: #ffffff; border-right: 1px solid var(--line); }
[data-testid="stSidebar"] h1, [data-testid="stSidebar"] h2 { color: #172033; }
[data-testid="stMetric"] {
  background: var(--surface);
  border: 1px solid var(--line);
  border-radius: 14px;
  padding: 18px 20px;
  box-shadow: 0 2px 8px rgba(15,23,42,.035);
  min-height: 112px;
}
[data-testid="stMetricLabel"] { color: #64748b !important; font-size: .88rem !important; font-weight: 600 !important; }
[data-testid="stMetricValue"] { color: #111827 !important; font-size: 1.85rem !important; font-weight: 750 !important; }
[data-testid="stMetricDelta"] { font-size: .8rem !important; }
div[data-testid="stDataFrame"] { border: 1px solid var(--line); border-radius: 12px; overflow: hidden; }
div[data-testid="stPlotlyChart"] { background: #fff; border: 1px solid var(--line); border-radius: 14px; padding: 10px; }
.stButton > button, .stDownloadButton > button {
  border-radius: 10px; border: 1px solid #cbd5e1; font-weight: 600;
}
.stButton > button[kind="primary"] { background: var(--accent); }
[data-testid="stAlert"] { border-radius: 12px; }
.small-muted { color: var(--muted); font-size: .92rem; }
hr { border-color: var(--line); }
</style>
""", unsafe_allow_html=True)

@st.cache_resource(ttl=30)
def get_ch():
    if not CH_PASSWORD:
        raise RuntimeError("CLICKHOUSE_PASSWORD is empty. Set it in the project .env file.")
    return clickhouse_connect.get_client(
        host=CH_HOST, port=CH_PORT, username=CH_USER, password=CH_PASSWORD,
        database=CH_DATABASE, connect_timeout=5, send_receive_timeout=15
    )

def q(sql, parameters=None):
    return get_ch().query_df(sql, parameters=parameters or {})

def connect_status():
    try:
        r = requests.get(f"{CONNECT_URL}/connectors", timeout=3)
        r.raise_for_status()
        names = r.json()
        statuses = []
        for name in names:
            sr = requests.get(f"{CONNECT_URL}/connectors/{name}/status", timeout=3)
            sr.raise_for_status()
            data = sr.json()
            cstate = data.get("connector", {}).get("state", "UNKNOWN")
            tasks = data.get("tasks", [])
            task_states = [t.get("state", "UNKNOWN") for t in tasks]
            statuses.append({
                "connector": name,
                "connector_state": cstate,
                "task_state": ", ".join(task_states) if task_states else "No tasks",
            })
        return True, pd.DataFrame(statuses), None
    except Exception as e:
        return False, pd.DataFrame(), str(e)

def kafka_status():
    consumer = None
    try:
        consumer = Consumer({
            "bootstrap.servers": KAFKA_BOOTSTRAP,
            "group.id": f"{KAFKA_GROUP}-dashboard-healthcheck",
            "enable.auto.commit": False,
            "session.timeout.ms": 6000,
        })
        md = consumer.list_topics(timeout=4)
        found = []
        for topic in TOPICS:
            if topic in md.topics and md.topics[topic].error is None:
                found.append({"topic": topic, "partitions": len(md.topics[topic].partitions), "status": "Available"})
            else:
                found.append({"topic": topic, "partitions": 0, "status": "Missing"})
        return True, pd.DataFrame(found), None
    except Exception as e:
        return False, pd.DataFrame(), str(e)
    finally:
        if consumer is not None:
            consumer.close()

def load_metrics():
    # The event table schema is taken from the running project:
    # event_id, topic, kafka_partition, kafka_offset, message_key, payload,
    # operation, source_ts_ms, kafka_timestamp, ingested_at.
    summary = q(f"""
        SELECT
            count() AS total_events,
            countIf(operation = 'r') AS snapshot_events,
            countIf(operation = 'c') AS insert_events,
            countIf(operation = 'u') AS update_events,
            countIf(operation = 'd') AS delete_events,
            uniqExact(topic) AS active_topics,
            max(ingested_at) AS last_ingested_at
        FROM {CH_DATABASE}.v_cdc_events
    """)
    by_op = q(f"""
        SELECT operation, count() AS event_count
        FROM {CH_DATABASE}.v_cdc_events
        GROUP BY operation ORDER BY operation
    """)
    by_topic = q(f"""
        SELECT topic, count() AS event_count, max(ingested_at) AS last_event_at
        FROM {CH_DATABASE}.v_cdc_events
        GROUP BY topic ORDER BY event_count DESC
    """)
    recent = q(f"""
        SELECT event_id, topic, kafka_partition, kafka_offset, message_key,
               operation, source_ts_ms, kafka_timestamp, ingested_at, payload
        FROM {CH_DATABASE}.v_cdc_events
        ORDER BY ingested_at DESC
        LIMIT 200
    """)
    timeline = q(f"""
        SELECT toStartOfMinute(ingested_at) AS minute, count() AS events
        FROM {CH_DATABASE}.v_cdc_events
        WHERE ingested_at >= now() - INTERVAL 60 MINUTE
        GROUP BY minute ORDER BY minute
    """)
    return summary.iloc[0].to_dict(), by_op, by_topic, recent, timeline

# ---------- Sidebar ----------
st.sidebar.title("⚡ CDC Control Room")
st.sidebar.caption("Loan Data Warehouse · Student Lab")
auto = st.sidebar.toggle("Auto refresh", value=True)
refresh_sec = st.sidebar.select_slider("Refresh interval", options=[1, 2, 3, 5, 10, 15, 30], value=3)
if auto:
    st_autorefresh(interval=refresh_sec * 1000, key="cdc_refresh")
if st.sidebar.button("Refresh now", use_container_width=True):
    st.cache_data.clear()
    st.rerun()
st.sidebar.divider()
page = st.sidebar.radio("Dashboard pages", [
    "Overview", "Live Event Stream", "Kafka Topics", "Connector Health", "Event Explorer"
])
st.sidebar.caption(f"ClickHouse: {CH_HOST}:{CH_PORT}")
st.sidebar.caption(f"Kafka: {KAFKA_BOOTSTRAP}")

st.title("Real-Time CDC Monitoring")
st.markdown('<div class="small-muted">Observe database changes as they move through PostgreSQL, Debezium, Kafka, the Python consumer and ClickHouse.</div>', unsafe_allow_html=True)

try:
    with st.spinner("Loading CDC telemetry..."):
        metrics, op_df, topic_df, events_df, timeline_df = load_metrics()
    ch_ok, ch_error = True, None
except Exception as e:
    ch_ok, ch_error = False, str(e)
    st.error(f"Cannot read ClickHouse CDC data: {e}")
    st.info("Check CLICKHOUSE_HOST, CLICKHOUSE_USER, CLICKHOUSE_PASSWORD and confirm loan_dw.cdc_events exists.")
    st.stop()

conn_ok, conn_df, conn_error = connect_status()
kafka_ok, kafka_df, kafka_error = kafka_status()

# Global status ribbon
a, b, c = st.columns(3)
a.metric("ClickHouse", "Online" if ch_ok else "Offline", help=f"{CH_HOST}:{CH_PORT}")
b.metric("Debezium Connect", "Online" if conn_ok else "Offline", help=CONNECT_URL)
c.metric("Kafka broker", "Online" if kafka_ok else "Offline", help=KAFKA_BOOTSTRAP)

total = int(metrics.get("total_events") or 0)
if page == "Overview":
    st.subheader("Pipeline overview")
    m1, m2, m3, m4, m5 = st.columns(5)
    m1.metric("Total events", f"{total:,}")
    m2.metric("Snapshot", f"{int(metrics.get('snapshot_events') or 0):,}")
    m3.metric("Inserts", f"{int(metrics.get('insert_events') or 0):,}")
    m4.metric("Updates", f"{int(metrics.get('update_events') or 0):,}")
    m5.metric("Deletes", f"{int(metrics.get('delete_events') or 0):,}")

    left, right = st.columns([1, 1])
    with left:
        st.markdown("#### Events by operation")
        if not op_df.empty:
            labels = {"r": "Snapshot (r)", "c": "Insert (c)", "u": "Update (u)", "d": "Delete (d)"}
            op_df["operation_label"] = op_df["operation"].map(labels).fillna(op_df["operation"])
            st.plotly_chart(px.pie(op_df, names="operation_label", values="event_count", hole=.55), use_container_width=True)
        else:
            st.info("No CDC events have been ingested yet.")
    with right:
        st.markdown("#### Events by source topic")
        if not topic_df.empty:
            st.plotly_chart(px.bar(topic_df, x="event_count", y="topic", orientation="h"), use_container_width=True)
    st.markdown("#### Ingestion activity · last 60 minutes")
    if not timeline_df.empty:
        st.plotly_chart(px.area(timeline_df, x="minute", y="events"), use_container_width=True)
    else:
        st.info("No events in the last 60 minutes.")
    st.markdown("#### Latest events")
    show = events_df.drop(columns=["payload"], errors="ignore").head(10)
    st.dataframe(show, use_container_width=True, hide_index=True)
    st.caption(f"Last event ingested: {metrics.get('last_ingested_at')}")

elif page == "Live Event Stream":
    st.subheader("Live CDC event stream")
    f1, f2 = st.columns(2)
    topic_values = ["All"] + sorted(events_df["topic"].dropna().unique().tolist())
    op_values = ["All", "r", "c", "u", "d"]
    selected_topic = f1.selectbox("Source topic", topic_values)
    selected_op = f2.selectbox("Operation", op_values)
    filtered = events_df.copy()
    if selected_topic != "All":
        filtered = filtered[filtered["topic"] == selected_topic]
    if selected_op != "All":
        filtered = filtered[filtered["operation"] == selected_op]
    st.caption(f"Showing {len(filtered)} of up to 200 latest events · refresh every {refresh_sec}s" if auto else f"Showing {len(filtered)} of up to 200 latest events · auto refresh off")
    display = filtered.drop(columns=["payload"], errors="ignore")
    st.dataframe(display, use_container_width=True, hide_index=True)
    st.download_button("Download visible events (CSV)", display.to_csv(index=False), "cdc_events.csv", "text/csv")

elif page == "Kafka Topics":
    st.subheader("Kafka topic availability")
    if kafka_ok:
        st.success("Kafka broker is reachable from the dashboard container.")
        st.dataframe(kafka_df, use_container_width=True, hide_index=True)
    else:
        st.error(f"Kafka connection failed: {kafka_error}")
    st.markdown("#### Events landed per topic")
    st.dataframe(topic_df, use_container_width=True, hide_index=True)
    st.caption("Topic availability is checked against Kafka metadata. Event counts are read from ClickHouse.")

elif page == "Connector Health":
    st.subheader("Debezium connector and task health")
    if conn_ok:
        if conn_df.empty:
            st.warning("Connect REST API is reachable, but no connectors are registered.")
        else:
            st.dataframe(conn_df, use_container_width=True, hide_index=True)
            all_running = (conn_df["connector_state"] == "RUNNING").all() and conn_df["task_state"].str.contains("RUNNING").all()
            if all_running:
                st.success("All listed connectors and tasks are RUNNING.")
            else:
                st.warning("One or more connectors/tasks are not RUNNING. Inspect Kafka Connect logs.")
    else:
        st.error(f"Debezium Connect API unavailable: {conn_error}")
    st.markdown("#### Pipeline stages")
    stages = pd.DataFrame([
        {"stage": "PostgreSQL source", "monitor": "Debezium source connector"},
        {"stage": "Debezium", "monitor": "Connector/task state via REST API"},
        {"stage": "Kafka", "monitor": "Broker and topic metadata"},
        {"stage": "Python CDC consumer", "monitor": "Observed indirectly through ClickHouse ingestion"},
        {"stage": "ClickHouse", "monitor": "Database query and event landing"},
    ])
    st.dataframe(stages, use_container_width=True, hide_index=True)
    st.caption("The dashboard does not use Docker socket access. Consumer health is inferred from event arrival; a separate heartbeat/metrics endpoint can be added later for direct process health.")

elif page == "Event Explorer":
    st.subheader("Inspect a Debezium event")
    if events_df.empty:
        st.info("No CDC events are available.")
    else:
        options = events_df.apply(lambda r: f"{r['ingested_at']} · {r['topic']} · {r['operation']} · offset {r['kafka_offset']}", axis=1).tolist()
        selected = st.selectbox("Choose an event", options)
        idx = options.index(selected)
        row = events_df.iloc[idx]
        x, y, z = st.columns(3)
        x.metric("Operation", str(row["operation"]))
        y.metric("Kafka partition", int(row["kafka_partition"]))
        z.metric("Kafka offset", int(row["kafka_offset"]))
        st.write("**Topic:**", row["topic"])
        st.write("**Message key:**", row["message_key"])
        try:
            payload = json.loads(row["payload"]) if row["payload"] else {}
            before, after = st.columns(2)
            with before:
                st.markdown("#### Before")
                st.json(payload.get("before"))
            with after:
                st.markdown("#### After")
                st.json(payload.get("after"))
            with st.expander("Full Debezium envelope"):
                st.json(payload)
        except Exception:
            st.code(str(row["payload"]), language="json")

st.divider()
st.caption("Teaching note: r = initial snapshot, c = insert, u = update, d = delete. This dashboard is read-only and polls ClickHouse/Kafka Connect; it does not modify OLTP data or ETL outputs.")
