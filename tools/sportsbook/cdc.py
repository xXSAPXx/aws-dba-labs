"""The sportsbook's change data capture connector, read the way Debezium reads MySQL (the sportsbook-cdc service).

Debezium joins the MySQL server as one more replica: with its own server_id it asks for the binlog after the GTIDs it
already has (COM_BINLOG_DUMP_GTID), and the server finds where that is. It sends each row change of the tables it
captures to Kafka, and Kafka Connect keeps its position, the offset. Here mysqlbinlog, MySQL's own client, reads the
binlog the same way. There is no Kafka: the connector counts the row changes and keeps the offset in a file.
Without an offset it first makes a full copy of the tables, like Debezium's first start (snapshot.mode=initial).

MySQL keeps no binlog for a reader that is gone (PostgreSQL's replication slots do). When the binlogs after the
offset are purged while the connector is stopped (binlog_expire_logs_seconds), it can't resume: Debezium fails,
and so does this service. Without the offset file, the next start makes a new full copy.
"""

import json
import logging
import os
import re
import subprocess
import tempfile
import threading
import time

from common import connect, short_error

LOG = logging.getLogger("sportsbook.cdc")
REPORT_EVERY = 10  # seconds between log lines and offset saves (Kafka Connect: offset.flush.interval.ms)
GTID_NEXT = re.compile(r"SET @@SESSION\.GTID_NEXT= '([0-9a-fA-F-]+):(\d+)'")
ROW = re.compile(r"### (INSERT INTO|UPDATE|DELETE FROM) `([^`]+)`\.`([^`]+)`")
COMMIT_TIME = re.compile(r"immediate_commit_timestamp=(\d+)")
PURGED = "purged required binary logs"  # the server's error when the binlogs after the offset are gone


def parse_gtids(text):
    """'uuid:1-5:7,uuid2:1-3' -> {'uuid': [[1, 5], [7, 7]], 'uuid2': [[1, 3]]}"""
    gtids = {}
    for part in text.replace("\n", "").split(","):
        if part.strip():
            uuid, *ranges = part.strip().split(":")
            gtids[uuid] = [[int(a), int(b or a)] for a, _, b in (r.partition("-") for r in ranges)]
    return gtids


def format_gtids(gtids):
    return ",".join(uuid + "".join(f":{a}" if a == b else f":{a}-{b}" for a, b in ranges)
                    for uuid, ranges in gtids.items())


def add_gtid(gtids, uuid, number):
    ranges = gtids.setdefault(uuid, [])
    if ranges and ranges[-1][0] <= number <= ranges[-1][1] + 1:  # the usual case: the next one
        ranges[-1][1] = max(ranges[-1][1], number)
    elif not any(a <= number <= b for a, b in ranges):
        ranges.append([number, number])
        ranges.sort()


def load_offset(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)["gtids"]
    except FileNotFoundError:
        return None


def save_offset(path, gtids):
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump({"gtids": gtids, "saved_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, f)
    os.replace(path + ".tmp", path)


def snapshot(cfg, stop):
    """Debezium's full copy with its default locking (snapshot.locking.mode=minimal): the global read lock only while
    it reads the binlog position and the tables' structure, then every row in one REPEATABLE READ snapshot.
    Returns the position (GTID set), or None when stopped."""
    import pymysql

    # lock_wait_timeout: Debezium's snapshot.lock.timeout.ms (10 s). Every write on the server waits while it waits.
    conn = connect(cfg["db"], "debezium-snapshot", session={"lock_wait_timeout": 10}, read_timeout=None)
    try:
        with conn.cursor() as cur:
            begin = time.monotonic()
            cur.execute("FLUSH TABLES WITH READ LOCK")
            cur.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            cur.execute("START TRANSACTION WITH CONSISTENT SNAPSHOT")
            cur.execute("SHOW BINARY LOG STATUS")
            gtids = cur.fetchone()[4]  # Executed_Gtid_Set
            for table in cfg["tables"]:
                cur.execute(f"SHOW CREATE TABLE `{table}`")
            cur.execute("UNLOCK TABLES")  # ends the global read lock, not the transaction
            LOG.info("full copy: global read lock held %.2f s, position %s", time.monotonic() - begin, gtids)
        cur = conn.cursor(pymysql.cursors.SSCursor)  # rows as they come, not all in memory
        for table in cfg["tables"]:
            begin, rows = time.monotonic(), 0
            cur.execute(f"SELECT * FROM `{table}`")
            for rows, _ in enumerate(cur, 1):
                if rows % 100000 == 0 and stop.is_set():
                    return None  # closing the connection drops the rest
            LOG.info("full copy: %s, %d rows in %.0f s", table, rows, time.monotonic() - begin)
        conn.commit()
        return gtids
    finally:
        conn.close()


def stream(cfg, gtids, offset_path, stop):
    """Reads the binlog after the GTID set `gtids` until stop is set or mysqlbinlog ends.
    Returns the new position and mysqlbinlog's error text."""
    db, tables = cfg["db"], set(cfg["tables"])
    database = db.get("database", "sportsbook")
    done, counts, pending, behind = parse_gtids(gtids), {}, None, None
    with tempfile.NamedTemporaryFile("w", suffix=".cnf") as login, tempfile.TemporaryFile("w+") as errors:
        login.write(f'[client]\nuser="{db["user"]}"\npassword="{db["password"]}"\n')  # not on the command line
        login.flush()
        proc = subprocess.Popen(
            ["mysqlbinlog", f"--defaults-extra-file={login.name}", f"--host={db['host']}",
             f"--port={db.get('port', 3306)}", "--read-from-remote-source=BINLOG-DUMP-GTIDS",
             f"--exclude-gtids={gtids}", f"--connection-server-id={cfg['server_id']}", "--stop-never",
             "--base64-output=DECODE-ROWS", "--verbose",
             ""],  # no file name: the server finds the first binlog with a transaction the connector doesn't have
            stdout=subprocess.PIPE, stderr=errors, text=True, errors="replace")

        def watch():  # stop: end mysqlbinlog, and so the loop below
            while proc.poll() is None:
                if stop.wait(1):
                    proc.terminate()
                    return

        threading.Thread(target=watch, daemon=True).start()
        next_report = time.monotonic() + REPORT_EVERY
        for line in proc.stdout:
            if line.startswith("SET @@SESSION.GTID_NEXT"):
                if pending:  # a DDL statement has no COMMIT: the next transaction ends it
                    add_gtid(done, *pending)
                match = GTID_NEXT.match(line)
                pending = (match[1], int(match[2])) if match else None
            elif line.startswith("COMMIT/*!*/;"):
                if pending:
                    add_gtid(done, *pending)
                    pending = None
            elif line.startswith("### "):
                match = ROW.match(line)
                if match and match[2] == database and match[3] in tables:
                    key = (match[3], match[1].split()[0].lower())
                    counts[key] = counts.get(key, 0) + 1
            elif line.startswith("#") and "\tGTID\t" in line:
                match = COMMIT_TIME.search(line)
                if match:
                    behind = time.time() - int(match[1]) / 1e6
            if time.monotonic() >= next_report:
                gtids = format_gtids(done)
                save_offset(offset_path, gtids)
                changes = "; ".join(f"{table} {counts.get((table, 'insert'), 0)} inserts, "
                                    f"{counts.get((table, 'update'), 0)} updates, {counts.get((table, 'delete'), 0)} deletes"
                                    for table in cfg["tables"])
                LOG.info("last %d s: %s. Behind the source: %s", REPORT_EVERY, changes,
                         "-" if behind is None else f"{max(behind, 0):.1f} s")
                counts, next_report = {}, time.monotonic() + REPORT_EVERY
        proc.wait()
        gtids = format_gtids(done)
        save_offset(offset_path, gtids)
        errors.seek(0)
        return gtids, " ".join(errors.read().split())


def run(cfg, offset_path, stop):
    host, server_id = cfg["db"]["host"], cfg["server_id"]
    gtids = load_offset(offset_path)
    if gtids is None:
        LOG.info("no offset in %s: a full copy of %s first", offset_path, ", ".join(cfg["tables"]))
        try:
            gtids = snapshot(cfg, stop)
        except Exception as exc:
            hint = " (the global read lock waited 10 s: a long statement was running)" if "1205" in str(exc) else ""
            LOG.error("the full copy failed: %s%s", short_error(exc), hint)
            raise SystemExit(1)
        if gtids is None:
            return
        save_offset(offset_path, gtids)
    while not stop.is_set():
        LOG.info("reading the binlog of %s as server_id %s, after %s", host, server_id, gtids)
        gtids, error = stream(cfg, gtids, offset_path, stop)
        if stop.is_set():
            LOG.info("stopped; offset saved in %s: %s", offset_path, gtids)
        elif PURGED in error:
            LOG.error("the position is lost: %s", error.removeprefix("ERROR: Got error reading packet from server: "))
            LOG.error("Debezium stops here too. Without the offset (rm %s) the next start makes a new full copy, "
                      "as Debezium does with snapshot.mode=when_needed.", offset_path)
            raise SystemExit(1)
        else:
            LOG.warning("the binlog reader stopped: %s. Reconnecting in 5 s", error or "no error")
            stop.wait(5)
