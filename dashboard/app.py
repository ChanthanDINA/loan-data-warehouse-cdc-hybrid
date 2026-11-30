import json
import os
from datetime import datetime, timezone

import clickhouse_connect
import pandas as pd
import requests
import psycopg2
from psycopg2.extras import RealDictCursor
import streamlit.components.v1 as components
import streamlit as st
import plotly.express as px
from streamlit_autorefresh import st_autorefresh
from confluent_kafka import Consumer, KafkaException

st.set_page_config(
    page_title="CDC Control Room | Data Operations",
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
PG_HOST = os.getenv("DEMO_PG_HOST", "postgres-lab")
PG_PORT = int(os.getenv("DEMO_PG_PORT", "5432"))
PG_DATABASE = os.getenv("DEMO_PG_DATABASE", "loan_oltp")
PG_USER = os.getenv("DEMO_PG_USER", "loan_demo_app")
PG_PASSWORD = os.getenv("DEMO_PG_PASSWORD", "")
TOPICS = [
    "loan_oltp.public.customers",
    "loan_oltp.public.loan_products",
    "loan_oltp.public.loan_applications",
    "loan_oltp.public.loan_status_history",
    "loan_oltp.public.cdc_demo_events",
]
OPERATION_LABELS = {"r": "Snapshot (r)", "c": "Insert (c)", "u": "Update (u)",
                    "d": "Delete (d)", "tombstone": "Tombstone", "unknown": "Tombstone"}

st.markdown("""
<style>
:root {
  --ink: #16233b;
  --muted: #56647b;
  --line: #dfe5ee;
  --surface: #ffffff;
  --canvas: #f3f5f9;
  --navy: #101f3c;
  --navy-2: #172b4d;
  --accent: #3156d4;
  --teal: #19a7a0;
}
.stApp { background: var(--canvas); color: var(--ink); }
.block-container { max-width: 1580px; padding: .35rem 2.2rem 3rem; }

/* Keep the Streamlit sidebar controls usable while removing the oversized top chrome. */
[data-testid="stHeader"] {
  height: 2rem;
  min-height: 2rem;
  background: transparent;
}
[data-testid="stDeployButton"] { display: none !important; }
[data-testid="stToolbar"] { height: 0 !important; }
[data-testid="stAppViewBlockContainer"] { padding-top: .25rem !important; }
h1, h2, h3 { color: var(--ink); letter-spacing: -.025em; }
h1 { font-size: 1.9rem !important; font-weight: 780 !important; }
h2 { font-size: 1.35rem !important; font-weight: 730 !important; }
h3 { font-size: 1.04rem !important; font-weight: 720 !important; }
p, label, .stMarkdown { color: var(--ink); }
[data-testid="stHeader"] { background: rgba(244,247,251,.88); }
[data-testid="stSidebar"] {
  background: var(--navy);
  border-right: 1px solid rgba(255,255,255,.07);
}
[data-testid="stSidebar"] * { color: #e7eefb; }
[data-testid="stSidebar"] [data-testid="stCaptionContainer"] p { color: #a9bad4 !important; }
[data-testid="stSidebar"] [data-testid="stMarkdownContainer"] hr { border-color: #344968; }
[data-testid="stSidebar"] [data-testid="stRadio"] label {
  padding: .42rem .5rem; border-radius: 9px; font-weight: 560;
}
[data-testid="stSidebar"] [data-testid="stRadio"] label:hover { background: rgba(255,255,255,.08); }
[data-testid="stSidebar"] [data-testid="stToggle"] label,
[data-testid="stSidebar"] [data-testid="stSelectSlider"] label { color: #dce7f7 !important; }
[data-testid="stMetric"] {
  background: var(--surface); border: 1px solid var(--line);
  border-radius: 15px; padding: 17px 19px; min-height: 112px;
  box-shadow: 0 3px 12px rgba(24,39,75,.045);
}
[data-testid="stMetricLabel"] { color: #56647b !important; font-size: .82rem !important; font-weight: 650 !important; }
[data-testid="stMetricValue"] { color: #15243b !important; font-size: 1.8rem !important; font-weight: 780 !important; }
[data-testid="stMetricDelta"] { font-size: .78rem !important; }
div[data-testid="stDataFrame"] {
  border: 1px solid var(--line); border-radius: 12px; overflow: hidden;
  background: white;
}
div[data-testid="stPlotlyChart"] {
  background: white; border: 1px solid var(--line); border-radius: 15px;
  padding: 9px; box-shadow: 0 3px 12px rgba(24,39,75,.035);
}
.stButton > button, .stDownloadButton > button {
  border-radius: 10px; border: 1px solid #d4dce8; font-weight: 700;
  min-height: 2.55rem; transition: all .16s ease;
}
/* Sidebar inherits light text globally; give its white/primary buttons explicit contrast. */
[data-testid="stSidebar"] .stButton > button {
  background: #3156d4 !important;
  color: #ffffff !important;
  border: 1px solid #3156d4 !important;
  font-weight: 750 !important;
  letter-spacing: .01em;
  box-shadow: 0 3px 9px rgba(0,0,0,.16);
}
[data-testid="stSidebar"] .stButton > button p,
[data-testid="stSidebar"] .stButton > button span {
  color: #ffffff !important;
}
[data-testid="stSidebar"] .stButton > button:hover {
  background: #2463d8 !important;
  border-color: #2463d8 !important;
  color: #ffffff !important;
}
.stButton > button[kind="primary"] {
  background: var(--accent); border-color: var(--accent); color: white;
}
.stButton > button:hover, .stDownloadButton > button:hover {
  border-color: var(--accent); color: var(--accent);
}
[data-testid="stAlert"] { border-radius: 12px; border-width: 1px; }
[data-testid="stExpander"] { border: 1px solid var(--line); border-radius: 12px; background: white; }
[data-testid="stTextInput"] input, [data-testid="stSelectbox"] > div,
[data-testid="stNumberInput"] input { border-radius: 9px; }
.small-muted { color: var(--muted); font-size: .9rem; }
.control-room-hero {
  padding: 6px 0 0; margin: 0 0 14px;
}
.control-room-eyebrow {
  color: var(--accent); text-transform: uppercase; letter-spacing: .1em;
  font-size: .69rem; font-weight: 750; margin-bottom: 7px;
}
.control-room-title { color: var(--ink); font-size: 1.5rem; font-weight: 700; letter-spacing: -.02em; }
.control-room-subtitle { color: var(--muted); font-size: .9rem; margin-top: 4px; }
.section-kicker {
  color: #718096; font-size: .72rem; font-weight: 750;
  letter-spacing: .11em; text-transform: uppercase; margin-bottom: 3px;
}
div[data-testid="stVerticalBlock"] > div:has(> div > .control-room-hero) { gap: .5rem; }
@media (max-width: 850px) {
  .block-container { padding: .25rem .8rem 2rem; }
  .control-room-title { font-size: 1.4rem; }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation-duration: .01ms !important; transition-duration: .01ms !important; }
}
</style>
""", unsafe_allow_html=True)

@st.cache_resource(ttl=30)
def get_ch():
    if not CH_PASSWORD:
        raise RuntimeError("CLICKHOUSE_PASSWORD is empty. Set it in the project .env file.")
    return clickhouse_connect.get_client(
        host=CH_HOST, port=CH_PORT, username=CH_USER, password=CH_PASSWORD,
        database=CH_DATABASE, connect_timeout=5, send_receive_timeout=15,
        # The client is shared by all browser sessions; ClickHouse rejects
        # concurrent queries that reuse one server session.
        autogenerate_session_id=False,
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
                "healthy": cstate == "RUNNING" and bool(task_states)
                           and all(state == "RUNNING" for state in task_states),
                "error": next((t["trace"].splitlines()[0] for t in tasks if t.get("trace")), ""),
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


def demo_pg_connection():
    if not PG_PASSWORD:
        raise RuntimeError("DEMO_PG_PASSWORD is not configured.")
    return psycopg2.connect(
        host=PG_HOST, port=PG_PORT, dbname=PG_DATABASE,
        user=PG_USER, password=PG_PASSWORD, connect_timeout=5
    )

def run_demo_operation(operation, record_id=None, student_name=None, city=None, status=None):
    """Execute parameterized DML only against the isolated cdc_demo_events table."""
    allowed = {"INSERT", "UPDATE", "DELETE"}
    if operation not in allowed:
        raise ValueError("Unsupported operation.")
    conn = demo_pg_connection()
    try:
        with conn:
            with conn.cursor(cursor_factory=RealDictCursor) as cur:
                if operation == "INSERT":
                    cur.execute("""
                        INSERT INTO public.cdc_demo_events (student_name, city, status)
                        VALUES (%s, %s, %s)
                        RETURNING demo_id, student_name, city, status, created_at, updated_at
                    """, (student_name, city, status))
                elif operation == "UPDATE":
                    cur.execute("""
                        UPDATE public.cdc_demo_events
                        SET student_name = %s, city = %s, status = %s, updated_at = now()
                        WHERE demo_id = %s
                        RETURNING demo_id, student_name, city, status, created_at, updated_at
                    """, (student_name, city, status, record_id))
                else:
                    cur.execute("""
                        DELETE FROM public.cdc_demo_events
                        WHERE demo_id = %s
                        RETURNING demo_id, student_name, city, status, created_at, updated_at
                    """, (record_id,))
                result = cur.fetchone()
                if result is None:
                    raise ValueError(f"No demo record found with demo_id={record_id}.")
                return dict(result)
    finally:
        conn.close()

def load_demo_records():
    conn = demo_pg_connection()
    try:
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            cur.execute("""
                SELECT demo_id, student_name, city, status, created_at, updated_at
                FROM public.cdc_demo_events ORDER BY demo_id DESC LIMIT 100
            """)
            return pd.DataFrame([dict(x) for x in cur.fetchall()])
    finally:
        conn.close()

# ---------- Sidebar ----------
st.info("The CDC Control Room is now part of the [Digital Loan Portal](http://localhost:8000). Sign in and open **CDC Control Room**.")
st.sidebar.markdown("## ◈ CDC Control Room")
st.sidebar.caption("DATA OPERATIONS  /  LOAN PLATFORM")
auto = st.sidebar.toggle("Auto refresh", value=True)
refresh_sec = st.sidebar.select_slider("Refresh interval", options=[1, 2, 3, 5, 10, 15, 30], value=3)
if auto:
    st_autorefresh(interval=refresh_sec * 1000, key="cdc_refresh")
if st.sidebar.button("Refresh now", use_container_width=True):
    st.cache_data.clear()
    st.rerun()
st.sidebar.divider()
page = st.sidebar.radio("Dashboard pages", [
    "Overview", "Live Pipeline", "CDC Playground", "Live Event Stream",
    "Kafka Topics", "Connector Health", "Event Explorer"
])
st.sidebar.caption(f"ClickHouse: {CH_HOST}:{CH_PORT}")
st.sidebar.caption(f"Kafka: {KAFKA_BOOTSTRAP}")

st.markdown("""
<div class="control-room-hero">
  <div class="control-room-eyebrow">DATA PLATFORM · OPERATIONS CONSOLE</div>
  <div class="control-room-title">CDC Control Room</div>
  <div class="control-room-subtitle">
    Monitor change-data-capture activity across PostgreSQL, Debezium, Kafka,
    the CDC consumer and ClickHouse.
  </div>
</div>
""", unsafe_allow_html=True)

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
            op_df["operation_label"] = op_df["operation"].map(OPERATION_LABELS).fillna(op_df["operation"])
            op_df = op_df.groupby("operation_label", as_index=False)["event_count"].sum()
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


elif page == "Live Pipeline":
    st.subheader("Live data movement")
    st.caption("Pipeline status is checked from ClickHouse, Kafka metadata and the Debezium Connect REST API.")
    conn_running = conn_ok and (not conn_df.empty) and conn_df["healthy"].all()
    kafka_running = kafka_ok and (not kafka_df.empty) and (kafka_df["status"] == "Available").all()
    ch_running = ch_ok
    consumer_seen = not events_df.empty
    consumer_recent = False
    if consumer_seen:
        try:
            latest = pd.to_datetime(events_df["ingested_at"], utc=True).max()
            consumer_recent = (pd.Timestamp.now(tz="UTC") - latest).total_seconds() < 180
        except Exception:
            consumer_recent = False
    consumer_running = consumer_recent
    stages = [
        ("PostgreSQL", "Source database", True, "Logical replication source"),
        ("Debezium", "Connector + task", bool(conn_running), "Captures WAL changes"),
        ("Kafka", f"Broker + {len(TOPICS)} source topics", bool(kafka_running), "Transports CDC messages"),
        ("Python Consumer", "Observed from recent landed events", bool(consumer_running), "Consumes Kafka and lands raw events"),
        ("ClickHouse", "loan_dw.cdc_events", bool(ch_running), f"{total:,} stored events"),
    ]
    # Render the complete lineage inside the components iframe so its styles
    # are isolated from Streamlit's parent page and cannot fall back to browser defaults.
    lineage = [
        {
            "name": "PostgreSQL",
            "role": "SOURCE DATABASE",
            "detail": "Logical replication source",
            "description": "Captures inserts, updates and deletes from the loan OLTP database.",
            "status": "CONFIGURED",
            "tone": "info",
            "icon": "▤",
        },
        {
            "name": "Debezium",
            "role": "CDC CONNECTOR",
            "detail": "Connector and task",
            "description": "Reads PostgreSQL WAL changes and publishes change events.",
            "status": "RUNNING" if conn_running else "CHECK STATUS",
            "tone": "ok" if conn_running else "warn",
            "icon": "⟳",
        },
        {
            "name": "Apache Kafka",
            "role": "EVENT STREAMING",
            "detail": "Broker and source topics",
            "description": "Buffers and distributes CDC messages to downstream consumers.",
            "status": "AVAILABLE" if kafka_running else "CHECK STATUS",
            "tone": "ok" if kafka_running else "warn",
            "icon": "≋",
        },
        {
            "name": "Python Consumer",
            "role": "EVENT PROCESSING",
            "detail": "Recent ingestion observation",
            "description": "Consumes Kafka events and writes raw CDC records to ClickHouse.",
            "status": "RECENT ACTIVITY" if consumer_running else "NO RECENT EVENT",
            "tone": "ok" if consumer_running else "warn",
            "icon": "⌘",
        },
        {
            "name": "ClickHouse",
            "role": "ANALYTICS DATABASE",
            "detail": "loan_dw.cdc_events",
            "description": "Stores landed CDC events for monitoring and analytics.",
            "status": "ONLINE" if ch_running else "OFFLINE",
            "tone": "ok" if ch_running else "warn",
            "icon": "▥",
        },
    ]

    cards_html = ""
    for idx, item in enumerate(lineage):
        cards_html += f"""
          <section class="stage-card">
            <div class="stage-top">
              <div class="stage-icon icon-{item['tone']}">{item['icon']}</div>
              <span class="stage-index">0{idx + 1}</span>
            </div>
            <div class="stage-role">{item['role']}</div>
            <div class="stage-name">{item['name']}</div>
            <div class="stage-detail">{item['detail']}</div>
            <div class="stage-status {item['tone']}"><span class="status-dot"></span>{item['status']}</div>
            <div class="stage-description">{item['description']}</div>
          </section>
        """
        if idx < len(lineage) - 1:
            cards_html += '<div class="lineage-link"><span></span><b>›</b></div>'

    lineage_html = f"""
    <!doctype html>
    <html>
    <head>
    <meta charset="utf-8">
    <style>
      * {{ box-sizing: border-box; }}
      body {{
        margin: 0; padding: 12px 2px 18px;
        background: transparent;
        font-family: Inter, ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
        color: #172b4d;
      }}
      .lineage-shell {{
        width: 100%; padding: 18px;
        background: linear-gradient(145deg, #ffffff 0%, #f8fbff 100%);
        border: 1px solid #e1e8f2; border-radius: 18px;
        box-shadow: 0 8px 24px rgba(15, 35, 65, .06);
      }}
      .lineage-heading {{
        display: flex; align-items: center; justify-content: space-between;
        gap: 12px; margin: 0 0 18px;
      }}
      .lineage-heading strong {{
        font-size: 13px; letter-spacing: .09em; color: #536782;
        text-transform: uppercase; font-weight: 800;
      }}
      .lineage-heading span {{
        color: #8291a7; font-size: 11px; font-weight: 600;
      }}
      .lineage-track {{
        display: flex; align-items: stretch; gap: 8px;
        overflow-x: auto; padding: 2px 2px 10px;
      }}
      .stage-card {{
        flex: 1 0 172px; min-width: 172px; max-width: 240px;
        min-height: 236px; padding: 17px 15px 15px;
        background: #fff; border: 1px solid #dce5f0; border-radius: 14px;
        box-shadow: 0 4px 12px rgba(19, 42, 75, .045);
        display: flex; flex-direction: column;
      }}
      .stage-top {{ display:flex; align-items:center; justify-content:space-between; }}
      .stage-icon {{
        width: 42px; height: 42px; border-radius: 12px;
        display:flex; align-items:center; justify-content:center;
        font-size: 25px; font-weight: 800;
      }}
      .icon-ok {{ background:#e8f7f0; color:#13845a; }}
      .icon-warn {{ background:#fff4df; color:#ad6b08; }}
      .icon-info {{ background:#eaf2ff; color:#2864bb; }}
      .stage-index {{ color:#a4b0c0; font-size:11px; font-weight:800; letter-spacing:.08em; }}
      .stage-role {{ margin-top:17px; color:#75859b; font-size:9px; font-weight:800; letter-spacing:.11em; }}
      .stage-name {{ margin-top:5px; color:#152b4b; font-size:17px; font-weight:800; line-height:1.2; }}
      .stage-detail {{ margin-top:5px; color:#718198; font-size:11px; line-height:1.4; min-height:30px; }}
      .stage-status {{
        display:inline-flex; align-items:center; gap:7px; align-self:flex-start;
        margin-top:13px; padding:6px 9px; border-radius:20px;
        font-size:9px; font-weight:850; letter-spacing:.045em;
      }}
      .stage-status.ok {{ background:#e8f7f0; color:#13764f; }}
      .stage-status.warn {{ background:#fff3df; color:#9a620b; }}
      .stage-status.info {{ background:#eaf2ff; color:#285da8; }}
      .status-dot {{ width:7px; height:7px; border-radius:50%; background:currentColor; }}
      .stage-description {{
        margin-top:auto; padding-top:13px; border-top:1px solid #edf1f6;
        color:#60728a; font-size:11px; line-height:1.5;
      }}
      .lineage-link {{
        flex: 0 0 26px; align-self:center; display:flex;
        align-items:center; justify-content:center; position:relative;
        color:#3984d8; font-size:27px; font-weight:400;
      }}
      .lineage-link span {{
        position:absolute; left:0; right:0; top:50%;
        height:2px; background:linear-gradient(90deg,#a8c9f2,#3c91e8);
      }}
      .lineage-link b {{
        position:relative; z-index:1; background:#f8fbff;
        padding:0 2px; line-height:1;
      }}
      .lineage-footnote {{
        margin:10px 2px 0; color:#8795a8; font-size:10px; line-height:1.45;
      }}
      @media(max-width:760px) {{
        .lineage-shell {{ padding:13px; }}
        .stage-card {{ flex-basis:165px; min-width:165px; }}
      }}
    </style>
    </head>
    <body>
      <div class="lineage-shell">
        <div class="lineage-heading">
          <strong>End-to-end CDC lineage</strong>
          <span>Source → Streaming → Processing → Analytics</span>
        </div>
        <div class="lineage-track">{cards_html}</div>
        <div class="lineage-footnote">
          Status reflects the checks available to this dashboard. PostgreSQL is shown as configured;
          consumer activity is inferred from recent ClickHouse ingestion.
        </div>
      </div>
    </body>
    </html>
    """
    components.html(lineage_html, height=330, scrolling=True)
    p1,p2,p3,p4=st.columns(4)
    p1.metric("CDC events", f"{total:,}")
    p2.metric("Topics available", f"{int(kafka_df['status'].eq('Available').sum()) if kafka_ok and not kafka_df.empty else 0}/{len(TOPICS)}")
    p3.metric("Connector tasks", "Healthy" if conn_running else "Check")
    p4.metric("Recent consumer activity", "Seen" if consumer_running else "No recent event")
    st.info("Consumer health is inferred from recent ClickHouse ingestion. For a definitive process heartbeat, add a consumer health endpoint or metrics exporter.")
    st.markdown("#### Latest events moving through the pipeline")
    st.dataframe(events_df.drop(columns=["payload"], errors="ignore").head(15), use_container_width=True, hide_index=True)

elif page == "CDC Playground":
    st.subheader("Hands-on CDC Playground")
    st.warning("This playground writes only to the isolated public.cdc_demo_events table. It does not modify your real customers, loans or loan status history.")
    try:
        demo_df = load_demo_records()
        st.markdown("#### Demo records")
        st.dataframe(demo_df, use_container_width=True, hide_index=True)
    except Exception as e:
        st.error(f"Playground database is not ready: {e}")
        st.info("Run the supplied database/cdc_demo_playground_setup.sql, configure DEMO_PG_* variables, and add the table to Debezium + the Python consumer topic list.")
        demo_df = pd.DataFrame()
    st.markdown("#### Execute a controlled database change")
    operation = st.radio("Operation", ["INSERT", "UPDATE", "DELETE"], horizontal=True, key="play_op")
    if operation == "INSERT":
        student_name = st.text_input("Student name", value="CDC Demo Student", key="insert_name")
        city = st.text_input("City", value="Phnom Penh", key="insert_city")
        status = st.selectbox("Status", ["NEW", "IN_PROGRESS", "COMPLETED"], key="insert_status")
        record_id = None
    elif operation == "UPDATE":
        if demo_df.empty:
            st.info("Insert a demo record first.")
            record_id = None
            student_name, city, status = None, None, None
        else:
            ids = demo_df["demo_id"].astype(int).tolist()
            record_id = st.selectbox("Select demo record ID", ids, key="update_id")
            current = demo_df[demo_df["demo_id"] == record_id].iloc[0]
            student_name = st.text_input("Student name", value=str(current["student_name"]), key=f"update_name_{record_id}")
            city = st.text_input("City", value=str(current["city"]), key=f"update_city_{record_id}")
            status = st.selectbox("Status", ["NEW", "IN_PROGRESS", "COMPLETED"], index=["NEW","IN_PROGRESS","COMPLETED"].index(current["status"]) if current["status"] in ["NEW","IN_PROGRESS","COMPLETED"] else 0, key=f"update_status_{record_id}")
    else:
        if demo_df.empty:
            st.info("No demo records available to delete.")
            record_id = None
        else:
            ids = demo_df["demo_id"].astype(int).tolist()
            record_id = st.selectbox("Select demo record ID to delete", ids, key="delete_id")
        student_name, city, status = None, None, None
    confirm = st.checkbox(f"I confirm executing {operation} against the isolated CDC demo table.", key=f"play_confirm_{operation}_{record_id}_{st.session_state.get('play_runs', 0)}")
    missing_target = operation != "INSERT" and record_id is None
    missing_text = operation != "DELETE" and not ((student_name or "").strip() and (city or "").strip())
    if st.button(f"Execute {operation}", type="primary", disabled=not confirm or missing_target or missing_text):
        try:
            result = run_demo_operation(operation, record_id, student_name, city, status)
            st.session_state["last_demo_result"] = {"operation": operation, "row": result, "time": datetime.now(timezone.utc).isoformat()}
        except Exception as e:
            st.error(f"Demo operation failed: {e}")
        else:
            # A new key clears the confirmation box so each change is confirmed again.
            st.session_state["play_runs"] = st.session_state.get("play_runs", 0) + 1
            st.rerun()
    if "last_demo_result" in st.session_state:
        last = st.session_state["last_demo_result"]
        st.markdown("#### Last playground action")
        st.success(f"{last['operation']} executed in PostgreSQL. It reaches ClickHouse via Debezium → Kafka → consumer.")
        st.write(f"Operation: **{last['operation']}** · Record ID: **{last['row'].get('demo_id')}**")
        demo_topic = "loan_oltp.public.cdc_demo_events"
        demo_events = events_df[events_df["topic"] == demo_topic].copy() if not events_df.empty else pd.DataFrame()
        if not demo_events.empty:
            st.success("CDC event(s) for the playground table have arrived in ClickHouse.")
            st.dataframe(demo_events.drop(columns=["payload"], errors="ignore").head(10), use_container_width=True, hide_index=True)
            chosen = demo_events.iloc[0]
            try:
                envelope = json.loads(chosen["payload"])
                before_col, after_col = st.columns(2)
                with before_col:
                    st.markdown("**Before**")
                    if envelope.get("before") is not None:
                        st.json(envelope["before"])
                    else:
                        st.info("No previous image (INSERT).")
                with after_col:
                    st.markdown("**After**")
                    if envelope.get("after") is not None:
                        st.json(envelope["after"])
                    else:
                        st.info("No after image (DELETE).")
            except Exception:
                pass
        else:
            st.info("No demo-table event is visible in the latest 200 events yet. Confirm Debezium table inclusion and consumer subscription, then wait for refresh.")

elif page == "Live Event Stream":
    st.subheader("Live CDC event stream")
    f1, f2 = st.columns(2)
    topic_values = ["All"] + sorted(events_df["topic"].dropna().unique().tolist())
    op_values = ["All"] + sorted(events_df["operation"].dropna().unique().tolist())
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
            all_running = conn_df["healthy"].all()
            if all_running:
                st.success("All listed connectors and tasks are RUNNING.")
            else:
                st.warning("One or more connectors/tasks are not RUNNING. Inspect Kafka Connect logs.")
                for item in conn_df[~conn_df["healthy"]].itertuples():
                    if item.error:
                        st.error(f"{item.connector}: {item.error}")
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
            before_value = payload.get("before")
            after_value = payload.get("after")
            with before:
                st.markdown("#### Before")
                if before_value is None:
                    st.info("No previous image — expected for INSERT and snapshot events, and for UPDATE "
                            "with the default PostgreSQL replica identity.")
                else:
                    st.json(before_value)
            with after:
                st.markdown("#### After")
                if after_value is None:
                    st.info("No after image — expected for a DELETE event.")
                else:
                    st.json(after_value)
            with st.expander("Full Debezium envelope"):
                st.json(payload)
        except Exception:
            st.code(str(row["payload"]), language="json")

st.divider()
st.caption("Operation reference: r = snapshot · c = insert · u = update · d = delete. Monitoring views are read-only; write operations are confined to the isolated CDC demo table.")


st.markdown(
    '<div style="border-top:1px solid #e3e9f1;margin-top:30px;padding-top:14px;'
    'color:#8793a5;font-size:12px;">CDC CONTROL ROOM&nbsp;&nbsp;·&nbsp;&nbsp;'
    'LOAN DATA PLATFORM&nbsp;&nbsp;·&nbsp;&nbsp;Operational telemetry and event inspection</div>',
    unsafe_allow_html=True
)
