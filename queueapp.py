"""Small transactional checksum queue. No external side effects."""
import hashlib
import json
import logging
import os
import re
import signal
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import psycopg

STOP = threading.Event()
LOCK = threading.Lock()
REQUESTS = {}
BUCKETS = (.01, .05, .1, .25, .5, 1, 2.5, 5)
LATENCY = [0] * len(BUCKETS)
TOTAL_SECONDS = 0.0
ID = re.compile(r"[a-zA-Z0-9_-]{1,60}\Z")
SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
 id text PRIMARY KEY, payload text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 done_at timestamptz, checksum text,
 CHECK ((done_at IS NULL) = (checksum IS NULL))
);
CREATE INDEX IF NOT EXISTS jobs_pending ON jobs (created_at,id) WHERE done_at IS NULL;
"""
log = logging.getLogger("queue")


def db():
    return psycopg.connect(
        host=os.environ.get("DB_HOST", "db"), dbname="platform",
        user=os.environ.get("DB_USER", "queue_runtime"), password=os.environ["DB_PASSWORD"], connect_timeout=3,
        options="-c statement_timeout=5000 -c lock_timeout=1500",
    )


def log_event(event, **fields):
    log.info(json.dumps({"event": event, **fields}, separators=(",", ":")))


def checksum(payload):
    return hashlib.sha256(payload.encode()).hexdigest()


def validate_job(value):
    if not isinstance(value, dict) or set(value) != {"id", "payload"}:
        raise ValueError("expected id and payload")
    key, payload = value["id"], value["payload"]
    if not isinstance(key, str) or not ID.fullmatch(key):
        raise ValueError("invalid id")
    if not isinstance(payload, str) or len(payload) > 1024 or "\x00" in payload:
        raise ValueError("invalid payload")
    try:
        payload.encode()
    except UnicodeError as error:
        raise ValueError("invalid Unicode payload") from error
    return key, payload


def submit(conn, key, payload):
    cur = conn.execute(
        "INSERT INTO jobs(id,payload) VALUES (%s,%s) ON CONFLICT DO NOTHING RETURNING id",
        (key, payload),
    )
    if cur.fetchone():
        return 202
    row = conn.execute("SELECT payload FROM jobs WHERE id=%s", (key,)).fetchone()
    return 200 if row and row[0] == payload else 409


def work_once(conn, *, delay=0, cpu_ms=0, claimed=lambda key: None):
    row = conn.execute(
        "SELECT id,payload FROM jobs WHERE done_at IS NULL "
        "ORDER BY created_at,id FOR UPDATE SKIP LOCKED LIMIT 1"
    ).fetchone()
    if not row:
        return None
    key, payload = row
    claimed(key)
    if delay:
        time.sleep(delay)
    if cpu_ms:
        deadline = time.thread_time() + cpu_ms / 1000
        while time.thread_time() < deadline:
            hashlib.sha256(payload.encode() * 4).digest()
    conn.execute(
        "UPDATE jobs SET checksum=%s, done_at=clock_timestamp() WHERE id=%s",
        (checksum(payload), key),
    )
    return key


def worker():
    delay = float(os.environ.get("JOB_DELAY", "0"))
    cpu_ms = int(os.environ.get("JOB_CPU_MS", "0"))
    if not 0 <= cpu_ms <= 300:
        raise ValueError("JOB_CPU_MS out of range")
    if not 0 <= delay <= 12:
        raise ValueError("JOB_DELAY out of range")
    while not STOP.is_set():
        try:
            with db() as conn:
                key = work_once(conn, delay=delay, cpu_ms=cpu_ms, claimed=lambda key: log_event("claimed", id=key))
            if key:
                log_event("completed", id=key)
            else:
                STOP.wait(.2)
        except (psycopg.OperationalError, psycopg.errors.UndefinedTable) as exc:
            log_event("db_unavailable", type=type(exc).__name__)
            STOP.wait(1)


def metrics():
    with db() as conn:
        pending, done, oldest = conn.execute(
            "SELECT count(*) FILTER(WHERE done_at IS NULL), "
            "count(*) FILTER(WHERE done_at IS NOT NULL), "
            "coalesce(extract(epoch from (clock_timestamp() - "
            "min(created_at) FILTER(WHERE done_at IS NULL))), 0) FROM jobs"
        ).fetchone()
    with LOCK:
        lines = [
            "# TYPE lab_queue_pending gauge", f"lab_queue_pending {pending}",
            "# TYPE lab_queue_completed gauge", f"lab_queue_completed {done}",
            "# TYPE lab_queue_oldest_seconds gauge", f"lab_queue_oldest_seconds {oldest}",
            "# TYPE lab_requests_total counter",
        ]
        lines.extend(f'lab_requests_total{{status="{s}"}} {n}' for s, n in sorted(REQUESTS.items()))
        count = sum(REQUESTS.values())
        lines += ["# TYPE lab_request_seconds histogram"]
        lines.extend(f'lab_request_seconds_bucket{{le="{b}"}} {v}' for b, v in zip(BUCKETS, LATENCY))
        lines += [f'lab_request_seconds_bucket{{le="+Inf"}} {count}',
                  f"lab_request_seconds_count {count}", f"lab_request_seconds_sum {TOTAL_SECONDS}"]
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(4)

    def log_message(self, *_):
        return

    def send(self, code, payload):
        global TOTAL_SECONDS
        content = payload.encode() if isinstance(payload, str) else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; version=0.0.4" if isinstance(payload, str)
                         else "application/json")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if self.path not in ("/live", "/ready", "/metrics"):
            elapsed = time.monotonic() - self.started
            with LOCK:
                REQUESTS[code] = REQUESTS.get(code, 0) + 1
                TOTAL_SECONDS += elapsed
                for i, boundary in enumerate(BUCKETS):
                    LATENCY[i] += elapsed <= boundary
            log_event("http", method=self.command, status=code, seconds=round(elapsed, 6))
        self.wfile.write(content)

    def do_GET(self):
        self.started = time.monotonic()
        try:
            if self.path == "/live":
                return self.send(200, {"ok": True})
            if self.path == "/ready":
                if STOP.is_set():
                    return self.send(503, {"error": "draining"})
                with db() as conn:
                    conn.execute("SELECT 1 FROM jobs LIMIT 1")
                return self.send(200, {"ok": True})
            if self.path == "/metrics":
                return self.send(200, metrics())
            if self.path.startswith("/jobs/") and ID.fullmatch(self.path[6:]):
                with db() as conn:
                    row = conn.execute(
                        "SELECT checksum FROM jobs WHERE id=%s", (self.path[6:],)
                    ).fetchone()
                if row is not None:
                    return self.send(200, {"state": "done" if row[0] else "pending", "checksum": row[0]})
            return self.send(404, {"error": "not found"})
        except psycopg.Error as error:
            log_event("db_request_failed", type=type(error).__name__)
            return self.send(503, {"error": "database unavailable"})

    def do_POST(self):
        self.started = time.monotonic()
        if self.path != "/jobs":
            return self.send(404, {"error": "not found"})
        if STOP.is_set():
            return self.send(503, {"error": "draining"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 8192:
                raise ValueError()
            key, payload = validate_job(json.loads(self.rfile.read(length)))
        except (ValueError, TimeoutError, RecursionError):
            return self.send(400, {"error": "invalid job"})
        try:
            with db() as conn:
                code = submit(conn, key, payload)
            return self.send(code, {"id": key} if code != 409 else {"error": "id already used"})
        except psycopg.Error as error:
            log_event("db_request_failed", type=type(error).__name__)
            return self.send(503, {"error": "database unavailable"})


class Server(ThreadingHTTPServer):
    daemon_threads = False
    slots = threading.BoundedSemaphore(24)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()


def main():
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    signal.signal(signal.SIGTERM, lambda *_: STOP.set())
    mode = sys.argv[1]
    if mode == "migrate":
        with db() as conn:
            conn.execute(SCHEMA)
            conn.execute("GRANT SELECT, INSERT, UPDATE ON jobs TO queue_runtime")
    elif mode == "worker":
        worker()
    elif mode == "api":
        with Server(("0.0.0.0", 8080), Handler) as server:
            server.timeout = .25
            while not STOP.is_set():
                server.handle_request()
    else:
        raise SystemExit("use migrate, worker or api")


if __name__ == "__main__":
    main()
