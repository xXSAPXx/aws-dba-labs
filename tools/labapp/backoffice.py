"""labapp back office: support staff and finance, next to the shop's traffic.

SPOILERS. Every query here is slow on purpose: they are the back office exercises of schema/shop/README.md.
Don't fix them here. The data some of them need comes from schema/shop/changes/1006-data-back-office.sql.

One thread and one connection per role (shop_support, shop_reporting), at a low rate. A connection is replaced
after LIFETIME seconds, like in an application's connection pool, so a changed role setting (ALTER ROLE ... SET)
reaches the queries within that time. Off by default: `labapp load back-office on | off` switches it.
"""

import random
import threading
import time

from common import LOG, connect, short_error

LIFETIME = 300  # seconds
FIRST = 60  # seconds after the start of the workload

LAST_ORDERS_IN_CHF_SQL = """
SELECT id, customer_id, status, total_amount, created_at
FROM shop.orders
WHERE currency = 'CHF'
ORDER BY created_at DESC
LIMIT 10"""

PRODUCT_STOCK_HISTORY_SQL = """
SELECT reason, count(*) AS movements, sum(quantity) AS units, max(created_at) AS last_movement
FROM shop.stock_movements
WHERE product_id = %s
GROUP BY reason"""

CUSTOMER_SEARCH_SQL = """
SELECT id, email, first_name, last_name, country_code, status
FROM shop.customers
WHERE email ILIKE %s
ORDER BY id
LIMIT 50"""

CUSTOMER_OVERVIEW_SQL = """
SELECT p.category_id, count(*) AS lines, sum(oi.quantity * oi.unit_price) AS spent, max(s.delivered_at) AS last_delivery
FROM shop.orders o
JOIN shop.order_items oi ON oi.order_id = o.id
JOIN shop.products p ON p.id = oi.product_id
LEFT JOIN shop.shipments s ON s.order_id = o.id
WHERE o.customer_id = %s
GROUP BY p.category_id
ORDER BY spent DESC"""

HALF_OF_REVENUE_SQL = """
SELECT count(*) AS lines, min(value) AS smallest
FROM (SELECT quantity * unit_price AS value,
             sum(quantity * unit_price) OVER (ORDER BY quantity * unit_price DESC, id) AS running
      FROM shop.order_items) l
WHERE running <= (SELECT sum(quantity * unit_price) / 2 FROM shop.order_items)"""

AREA_BESTSELLERS_SQL = """
SELECT oi.product_id, sum(oi.quantity) AS units
FROM shop.customer_addresses a
JOIN shop.orders o ON o.shipping_address_id = a.id
JOIN shop.order_items oi ON oi.order_id = o.id
WHERE a.country_code = %s AND a.city = %s AND a.postal_code = %s
GROUP BY oi.product_id
ORDER BY units DESC
LIMIT 20"""


class Query:
    """One query: every `every` seconds, with the values params() returns. prepare: as a prepared statement."""

    def __init__(self, every, sql, params=tuple, prepare=False):
        self.every = every
        self.sql = sql
        self.params = params
        self.prepare = prepare


def queries(shop):
    reseller = shop.customer_lo + shop.customer_n - 1  # the last generated customer

    def product():
        return (shop.product_lo + random.randrange(shop.product_n),)

    def part_of_an_email():
        return (f"%{random.randint(10000, 99999)}%",)

    def customer():
        return (reseller if random.random() < 0.2 else shop.customer(),)

    return {
        "support": [
            Query(5, PRODUCT_STOCK_HISTORY_SQL, product),
            Query(4, CUSTOMER_SEARCH_SQL, part_of_an_email),
            Query(5, CUSTOMER_OVERVIEW_SQL, customer, prepare=True),
            Query(30, LAST_ORDERS_IN_CHF_SQL),
        ],
        "reporting": [
            Query(30, AREA_BESTSELLERS_SQL, lambda: ("BG", "Sofia", "1000")),
            Query(180, HALF_OF_REVENUE_SQL),
        ],
    }


class BackOffice:
    def __init__(self, cfg, shop, metrics, stop):
        self.dsn = cfg["dsn"]
        self.timeout = float(cfg.get("timeout", 2.0))
        self.enabled = bool(cfg.get("back_office", False))
        self.queries = queries(shop)
        self.metrics = metrics
        self.stop = stop
        for role in self.queries:
            for result in ("ok", "error"):
                metrics.back_office_queries.labels(role, result)

    def start(self):
        for role in self.queries:
            if role in self.dsn:
                threading.Thread(target=self._run, args=(role,), name=f"back-office-{role}", daemon=True).start()
            else:
                LOG.warning("back office: no connection for %s in the workload configuration (dsn)", role)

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
                    if conn is None or conn.closed or now - opened > LIFETIME:
                        self._close(conn)
                        conn = connect(self.dsn[role], self.timeout, "labapp-back-office")
                        opened = now
                    conn.execute(query.sql, query.params(), prepare=query.prepare).fetchall()
                    result, failing = "ok", False
                except Exception as exc:
                    if not failing:  # once, not at every try while the database is down
                        LOG.warning("back office (%s): %s", role, short_error(exc))
                    result, failing = "error", True
                    self._close(conn)
                    conn = None
                self.metrics.back_office_queries.labels(role, result).inc()
        self._close(conn)
