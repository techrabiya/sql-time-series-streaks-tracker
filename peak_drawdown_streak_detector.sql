-- 1. Peak Drawdown & Breach Streak Detector (with Missing-Date Guard)
DROP TABLE IF EXISTS system_events;

CREATE TABLE system_events (
  service_id VARCHAR(20),
  event_date DATE,
  metric_value INT,
  threshold_val INT
);

INSERT INTO system_events (service_id, event_date, metric_value, threshold_val) VALUES
  ('AUTH', '2026-12-01', 80, 100),
  ('AUTH', '2026-12-02', 120, 100),
  ('AUTH', '2026-12-03', 140, 100),
  ('AUTH', '2026-12-04', 130, 100),
  ('AUTH', '2026-12-05', 90, 100),
  ('AUTH', '2026-12-06', 150, 100),
  ('AUTH', '2026-12-07', 160, 100),
  ('AUTH', '2026-12-08', 155, 100),
  ('AUTH', '2026-12-09', 145, 100),
  ('PAY', '2026-12-01', 210, 200),
  ('PAY', '2026-12-02', 250, 200),
  ('PAY', '2026-12-03', 230, 200),
  ('PAY', '2026-12-04', 180, 200),
  ('PAY', '2026-12-05', 220, 200),
  ('PAY', '2026-12-06', 290, 200),
  ('PAY', '2026-12-07', 240, 200),
  ('SEARCH', '2026-12-01', 70, 50),
  ('SEARCH', '2026-12-02', 80, 50),
  ('SEARCH', '2026-12-04', 90, 50),
  ('SEARCH', '2026-12-05', 95, 50);

WITH ordered_events AS (
  SELECT
    service_id,
    event_date,
    metric_value,
    threshold_val,
    MAX(metric_value) OVER (
      PARTITION BY service_id
      ORDER BY event_date
      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS running_peak,
    CASE
      WHEN metric_value > threshold_val THEN 1
      ELSE 0
    END AS is_breach,
    LAG(event_date) OVER (
      PARTITION BY service_id
      ORDER BY event_date
    ) AS prev_date
  FROM system_events
),
with_drawdown AS (
  SELECT
    service_id,
    event_date,
    metric_value,
    threshold_val,
    running_peak,
    running_peak - metric_value AS drawdown,
    is_breach,
    CASE
      WHEN is_breach = 1
       AND (
         COALESCE(
           LAG(is_breach) OVER (PARTITION BY service_id ORDER BY event_date),
           0
         ) = 0
         OR prev_date IS NULL
         OR ROUND(JULIANDAY(event_date) - JULIANDAY(prev_date)) <> 1
       )
      THEN 1
      ELSE 0
    END AS is_new_streak
  FROM ordered_events
),
with_island_ids AS (
  SELECT
    service_id,
    event_date,
    metric_value,
    running_peak,
    drawdown,
    is_breach,
    SUM(is_new_streak) OVER (
      PARTITION BY service_id
      ORDER BY event_date
      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS island_id
  FROM with_drawdown
),
breach_streaks AS (
  SELECT
    service_id,
    island_id,
    MIN(event_date) AS streak_start_date,
    MAX(event_date) AS streak_end_date,
    COUNT(*) AS streak_days,
    MAX(metric_value) AS peak_value_in_streak,
    MAX(running_peak) AS max_running_peak_in_streak,
    MAX(drawdown) AS max_drawdown_in_streak
  FROM with_island_ids
  WHERE is_breach = 1
  GROUP BY
    service_id,
    island_id
  HAVING COUNT(*) >= 3
)
SELECT
  service_id,
  streak_start_date,
  streak_end_date,
  streak_days,
  peak_value_in_streak,
  max_running_peak_in_streak,
  max_drawdown_in_streak,
  ROW_NUMBER() OVER (
    PARTITION BY service_id
    ORDER BY
      streak_days DESC,
      peak_value_in_streak DESC,
      streak_end_date DESC
  ) AS streak_rank
FROM breach_streaks
ORDER BY
  service_id,
  streak_rank;


-- 2. High-Value Success Streak & Spend Ranker
DROP TABLE IF EXISTS user_transactions;

CREATE TABLE user_transactions (
  user_id VARCHAR(10),
  txn_date DATE,
  amount INT,
  status VARCHAR(10)
);

INSERT INTO user_transactions (user_id, txn_date, amount, status) VALUES
  ('U1', '2026-12-01', 1200, 'SUCCESS'),
  ('U1', '2026-12-02', 1500, 'SUCCESS'),
  ('U1', '2026-12-03', 1800, 'SUCCESS'),
  ('U1', '2026-12-04', 2000, 'FAILED'),
  ('U1', '2026-12-05', 1100, 'SUCCESS'),
  ('U1', '2026-12-06', 1300, 'SUCCESS'),
  ('U1', '2026-12-07', 1600, 'SUCCESS'),
  ('U2', '2026-12-01', 900,  'SUCCESS'),
  ('U2', '2026-12-02', 2500, 'SUCCESS'),
  ('U2', '2026-12-03', 2700, 'SUCCESS'),
  ('U2', '2026-12-04', 3000, 'SUCCESS');

WITH tagged_txns AS (
  SELECT
    user_id,
    txn_date,
    amount,
    status,
    CASE
      WHEN status = 'SUCCESS' AND amount >= 1000 THEN 1
      ELSE 0
    END AS is_high_val
  FROM user_transactions
),
streak_markers AS (
  SELECT
    user_id,
    txn_date,
    amount,
    is_high_val,
    CASE
      WHEN is_high_val = 1
       AND COALESCE(
             LAG(is_high_val) OVER (PARTITION BY user_id ORDER BY txn_date),
             0
           ) = 0
      THEN 1
      ELSE 0
    END AS new_group
  FROM tagged_txns
),
grouped_txns AS (
  SELECT
    user_id,
    txn_date,
    amount,
    is_high_val,
    SUM(new_group) OVER (
      PARTITION BY user_id
      ORDER BY txn_date
      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS group_id
  FROM streak_markers
),
qualified_streaks AS (
  SELECT
    user_id,
    group_id,
    MIN(txn_date) AS streak_start,
    MAX(txn_date) AS streak_end,
    COUNT(*) AS streak_len,
    SUM(amount) AS total_streak_spend
  FROM grouped_txns
  WHERE is_high_val = 1
  GROUP BY user_id, group_id
  HAVING COUNT(*) >= 3
)
SELECT
  user_id,
  streak_start,
  streak_end,
  streak_len,
  total_streak_spend,
  ROW_NUMBER() OVER (
    PARTITION BY user_id
    ORDER BY streak_len DESC, total_streak_spend DESC, streak_end DESC
  ) AS user_streak_rank
FROM qualified_streaks
ORDER BY user_id, user_streak_rank;
