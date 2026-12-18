"""The sportsbook's back office: support staff and finance, next to the players' traffic.

SPOILERS. Every query here is slow on purpose: they are the back office exercises of schema/sportsbook/README.md.
Don't fix them here. The data some of them need comes from schema/sportsbook/changes/1004b-data-back-office.sql.

One thread and one connection per role (sb_support, sb_reporting), at a low rate. A connection is replaced after
LIFETIME seconds, like in an application's connection pool. Off by default: `sportsbook load back-office on | off`
switches it.
"""

import random
import threading
import time

from common import LOG, connect, short_error

LIFETIME = 300  # seconds
FIRST = 60  # seconds after the start of the workload
READ_TIMEOUT = 120.0  # seconds to wait for an answer

LAST_HIGH_STAKES_SQL = """
SELECT id, player_id, type, total_odds, status, payout, placed_at
FROM bets
WHERE stake = 2500
ORDER BY placed_at DESC
LIMIT 10"""

PLAYER_SEARCH_SQL = """
SELECT id, username, email, country_code, status, kyc_status
FROM players
WHERE email LIKE %s
ORDER BY id
LIMIT 50"""

VIP_OPEN_BETS_SQL = """
SELECT p.username, COUNT(*) AS open_bets, SUM(b.stake) AS staked, SUM(b.potential_payout) AS exposure
FROM players p
JOIN bets b ON b.player_id = p.id
WHERE p.username IN (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s) AND b.status = 'open'
GROUP BY p.username"""

CARD_PAYOUTS_SQL = """
SELECT COUNT(*) AS payouts, COALESCE(SUM(amount), 0) AS total
FROM payments
WHERE method = 'card' AND status = 'paid'"""

MONEY_FLOW_SQL = """
SELECT type, COUNT(*) AS movements, SUM(amount) AS total
FROM wallet_transactions
WHERE created_at >= NOW(3) - INTERVAL 15 MINUTE
GROUP BY type"""

BIGGEST_DAYS_SQL = """
SELECT player_id, DATE(placed_at) AS day, COUNT(*) AS bets, SUM(stake) AS staked
FROM bets
GROUP BY player_id, DATE(placed_at)
ORDER BY staked DESC
LIMIT 100"""


class Query:
    """One query: every `every` seconds, with the values params() returns."""

    def __init__(self, every, sql, params=tuple):
        self.every = every
        self.sql = sql
        self.params = params


def queries(book):
    def part_of_an_email():
        return (f"%{random.randint(10000, 99999)}%",)

    def vips():
        """Ten VIP players (every 200th of the generated ones); half of the time the bot, the last one, is among them."""
        ids = [200 * n for n in random.sample(range(1, book.players_n // 200), 10)]
        if random.random() < 0.5:
            ids[0] = book.players_n
        return tuple(f"player{i}" for i in ids)

    return {
        "support": [
            Query(3, PLAYER_SEARCH_SQL, part_of_an_email),
            Query(5, CARD_PAYOUTS_SQL),
            Query(15, VIP_OPEN_BETS_SQL, vips),
            Query(60, LAST_HIGH_STAKES_SQL),
        ],
        "reporting": [
            Query(20, MONEY_FLOW_SQL),
            Query(300, BIGGEST_DAYS_SQL),
        ],
    }


class BackOffice:
    def __init__(self, cfg, book, metrics, stop):
        self.db = cfg["db"]
        self.session = cfg.get("session", {})
        self.timeout = float(cfg.get("timeout", 5.0))
        self.enabled = bool(cfg.get("back_office", False))
        self.queries = queries(book)
        self.metrics = metrics
        self.stop = stop
        for role in self.queries:
            for result in ("ok", "error"):
                metrics.back_office_queries.labels(role, result)

    def start(self):
        for role in self.queries:
            if role in self.db:
                threading.Thread(target=self._run, args=(role,), name=f"back-office-{role}", daemon=True).start()
            else:
                LOG.warning("back office: no connection for %s in the workload configuration (db)", role)

    @staticmethod
    def _close(conn):
        try:
            if conn is not None:
                conn.close()
        except Exception:
            pass

    def _run(self, role):
        conn, opened, failing = None, 0.0, False
        started = time.monotonic()
        due = [started + FIRST + 2 * i for i in range(len(self.queries[role]))]
        while not self.stop.wait(0.5):
            if not self.enabled:
                self._close(conn)
                conn = None
                continue
            for i, query in enumerate(self.queries[role]):
                now = time.monotonic()
                if now < due[i] or not self.enabled or self.stop.is_set():
                    continue
                due[i] = now + query.every
                try:
                    if conn is None or not conn.open or now - opened > LIFETIME:
                        self._close(conn)
                        conn = connect(self.db[role], "sportsbook-back-office", self.session.get(role), self.timeout, READ_TIMEOUT)
                        opened = now
                    with conn.cursor() as cur:
                        cur.execute(query.sql, query.params())
                        cur.fetchall()
                    result, failing = "ok", False
                except Exception as exc:
                    if not failing:  # once, not at every try while the database is down
                        LOG.warning("back office (%s): %s", role, short_error(exc))
                    result, failing = "error", True
                    self._close(conn)
                    conn = None
                self.metrics.back_office_queries.labels(role, result).inc()
        self._close(conn)
