--liquibase formatted sql

-- SPOILERS: data for the back office exercises (see README, "Exercises"). Its queries are in tools/labapp/backoffice.py.

--changeset lab:1006-data-reseller context:data
--comment: One customer, a reseller's bot, places every sixth order: the last generated customer.
UPDATE shop.orders o
SET customer_id = r.id, shipping_address_id = r.address_id
FROM (SELECT c.id,
             (SELECT a.id FROM shop.customer_addresses a
               WHERE a.customer_id = c.id AND a.kind = 'shipping' ORDER BY a.id LIMIT 1) AS address_id
      FROM shop.customers c
      WHERE c.email LIKE 'customer%@example.com'
      ORDER BY c.id DESC LIMIT 1) r
WHERE o.id % 6 = 0;
--rollback SELECT 1;

--changeset lab:1006-data-swiss-orders context:data
--comment: The shop sold in Swiss francs until 300 days ago: a fifth of the orders before that.
UPDATE shop.orders SET currency = 'CHF'
WHERE created_at < now() - interval '300 days' AND id % 5 = 1;
--rollback UPDATE shop.orders SET currency = 'EUR' WHERE currency = 'CHF';

--changeset lab:1006-data-home-city context:data
--comment: A fifth of the customers live in the shop's home city, so country, city and postal code go together.
UPDATE shop.customer_addresses SET country_code = 'BG', city = 'Sofia', postal_code = '1000'
WHERE customer_id % 5 = 2;
--rollback SELECT 1;

--changeset lab:1006-data-vacuum-analyze context:data runInTransaction:false
--comment: Fresh statistics and visibility maps after the updates.
VACUUM (ANALYZE) shop.orders, shop.customer_addresses;
--rollback SELECT 1;
