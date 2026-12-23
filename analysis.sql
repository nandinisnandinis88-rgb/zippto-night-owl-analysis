-- Zippto Night Owl analysis (DuckDB SQL)
-- Cleaning: remove duplicate order_id rows and test orders,
-- convert legacy_pos UTC timestamps to IST (+5:30),
-- standardise city spellings. Night = 00:00-04:00 IST.
-- Since launch = 28 Sep 2026 onwards.

CREATE OR REPLACE VIEW cleaned AS
WITH deduped AS (
  SELECT * FROM (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id) AS rn
    FROM orders
  ) WHERE rn = 1 AND is_test = FALSE
)
SELECT *,
  CASE WHEN created_at LIKE '%Z'
       THEN CAST(REPLACE(created_at,'Z','') AS TIMESTAMP)
            + INTERVAL 5 HOUR + INTERVAL 30 MINUTE
       ELSE CAST(created_at AS TIMESTAMP) END AS ist_ts,
  CASE LOWER(TRIM(city))
    WHEN 'bangalore' THEN 'Bengaluru' WHEN 'blr' THEN 'Bengaluru'
    WHEN 'bengaluru' THEN 'Bengaluru' WHEN 'bombay' THEN 'Mumbai'
    WHEN 'mumbai' THEN 'Mumbai' WHEN 'gurgaon' THEN 'Gurugram'
    WHEN 'gurugram' THEN 'Gurugram' WHEN 'hyd' THEN 'Hyderabad'
    WHEN 'hyderabad' THEN 'Hyderabad' END AS city_clean
FROM deduped;

CREATE OR REPLACE VIEW delivered AS
SELECT *,
  EXTRACT(HOUR FROM ist_ts) < 4 AS is_night,
  ist_ts >= TIMESTAMP '2026-09-28 00:00:00' AS since_launch
FROM cleaned WHERE status = 'DELIVERED';

-- Q1: delivered orders after cleaning, all 16 weeks
SELECT COUNT(*) AS delivered_orders FROM delivered;

-- Q2: net GMV by city since launch (refunds linked to original order)
WITH refunds AS (
  SELECT d.city_clean, SUM(r.gmv) AS refund_gmv
  FROM cleaned r
  JOIN delivered d ON REPLACE(r.order_id,'-R','') = d.order_id
  WHERE r.status = 'REFUNDED' AND d.since_launch
  GROUP BY d.city_clean
)
SELECT d.city_clean, SUM(d.gmv) + COALESCE(MAX(r.refund_gmv),0) AS net_gmv
FROM delivered d LEFT JOIN refunds r USING (city_clean)
WHERE d.since_launch
GROUP BY d.city_clean ORDER BY net_gmv DESC;

-- Q3: share of night orders since launch
SELECT 100.0 * AVG(CASE WHEN is_night THEN 1 ELSE 0 END) AS night_share_pct
FROM delivered WHERE since_launch;

-- Q4: average order value, night vs day
SELECT is_night, AVG(gmv) AS aov
FROM delivered WHERE since_launch GROUP BY is_night;

-- Q5: on-time % , night vs day
SELECT is_night,
  100.0 * AVG(CASE WHEN delivered_minutes <= promised_minutes THEN 1 ELSE 0 END) AS on_time_pct
FROM delivered WHERE since_launch GROUP BY is_night;

-- Q6: contribution per order
-- net revenue = 22% of (gmv - discount) + delivery_fee
-- minus packaging 7, rider 58 night / 34 day,
-- minus night store cost 16 stores x 56 nights x 2300 spread over night orders
WITH x AS (
  SELECT *,
    0.22*(gmv-discount) + delivery_fee - 7
    - CASE WHEN is_night THEN 58 ELSE 34 END AS contrib
  FROM delivered WHERE since_launch
)
SELECT is_night,
  AVG(contrib) - CASE WHEN is_night
    THEN 16*56*2300.0 / COUNT(*) ELSE 0 END AS contribution_per_order
FROM x GROUP BY is_night;

-- Q7: contribution per night order by city (4 night stores per city)
WITH x AS (
  SELECT *,
    0.22*(gmv-discount) + delivery_fee - 7 - 58 AS contrib
  FROM delivered WHERE since_launch AND is_night
)
SELECT city_clean,
  AVG(contrib) - 4*56*2300.0 / COUNT(*) AS contribution_per_night_order
FROM x GROUP BY city_clean ORDER BY contribution_per_night_order;

-- Q8: night repeat rate
WITH per_customer AS (
  SELECT customer_id, COUNT(*) AS n
  FROM delivered WHERE since_launch AND is_night
  GROUP BY customer_id
)
SELECT 100.0 * AVG(CASE WHEN n >= 2 THEN 1 ELSE 0 END) AS repeat_rate_pct
FROM per_customer;

-- Q9: refund rate, night vs day (refund linked to original order)
WITH refunds AS (
  SELECT d.is_night, SUM(-r.gmv) AS refunded_gmv
  FROM cleaned r
  JOIN delivered d ON REPLACE(r.order_id,'-R','') = d.order_id
  WHERE r.status = 'REFUNDED' AND d.since_launch
  GROUP BY d.is_night
)
SELECT d.is_night, 100.0 * MAX(r.refunded_gmv) / SUM(d.gmv) AS refund_rate_pct
FROM delivered d JOIN refunds r USING (is_night)
WHERE d.since_launch GROUP BY d.is_night;

-- Q10: duplicate rows removed
SELECT COUNT(*) - COUNT(DISTINCT order_id) AS duplicates_removed FROM orders;

-- Q11: raw rows with UTC timestamps
SELECT COUNT(*) AS utc_rows FROM orders WHERE created_at LIKE '%Z';

-- Q12: experiment, night orders per assigned user and lift
WITH night_orders AS (
  SELECT customer_id, COUNT(*) AS n
  FROM delivered WHERE since_launch AND is_night
  GROUP BY customer_id
),
per_group AS (
  SELECT e.experiment_group,
    SUM(COALESCE(o.n,0)) * 1.0 / COUNT(*) AS orders_per_user
  FROM experiment_assignment e
  LEFT JOIN night_orders o USING (customer_id)
  GROUP BY e.experiment_group
)
SELECT *,
  100.0 * (MAX(CASE WHEN experiment_group='free_delivery' THEN orders_per_user END)
         / MAX(CASE WHEN experiment_group='control' THEN orders_per_user END) - 1) AS lift_pct
FROM per_group GROUP BY experiment_group, orders_per_user;
