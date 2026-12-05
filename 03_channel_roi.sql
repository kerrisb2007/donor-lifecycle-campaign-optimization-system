-- =====================================================================
-- 03_channel_roi.sql  |  Marketing channel financial ROI
-- ROI = (Revenue - Cost) / Cost ;  also ROAS = Revenue / Cost
-- =====================================================================

CREATE OR REPLACE VIEW v_channel_roi_monthly AS
SELECT s.spend_month,
       c.channel_id,
       c.channel_name,
       s.spend_amount                         AS cost,
       NVL(g.revenue,0)                       AS revenue,
       NVL(g.gift_count,0)                    AS gifts,
       NVL(g.donors,0)                        AS donors
FROM marketing_spend s
JOIN channels c ON c.channel_id = s.channel_id
LEFT JOIN (
    SELECT TRUNC(gift_date,'MM') AS gift_month, channel_id,
           SUM(gift_amount) AS revenue, COUNT(*) AS gift_count,
           COUNT(DISTINCT donor_id) AS donors
    FROM gifts GROUP BY TRUNC(gift_date,'MM'), channel_id
) g ON g.gift_month = s.spend_month AND g.channel_id = s.channel_id;

CREATE OR REPLACE VIEW v_channel_roi_summary AS
SELECT channel_id, channel_name,
       SUM(cost)                                          AS total_cost,
       SUM(revenue)                                       AS total_revenue,
       SUM(revenue) - SUM(cost)                           AS net_revenue,
       ROUND((SUM(revenue)-SUM(cost))/NULLIF(SUM(cost),0),2) AS roi,
       ROUND(SUM(revenue)/NULLIF(SUM(cost),0),2)          AS roas,
       ROUND(SUM(cost)/NULLIF(SUM(gifts),0),2)            AS cost_per_gift,
       ROUND(SUM(revenue)/NULLIF(SUM(gifts),0),2)         AS avg_gift,
       RANK() OVER (ORDER BY (SUM(revenue)-SUM(cost))/NULLIF(SUM(cost),0) DESC) AS roi_rank
FROM v_channel_roi_monthly
GROUP BY channel_id, channel_name;

-- Year-over-year ROI trend with window functions
CREATE OR REPLACE VIEW v_channel_roi_yearly AS
SELECT channel_name, yr, cost, revenue,
       ROUND((revenue-cost)/NULLIF(cost,0),2) AS roi,
       ROUND(revenue/NULLIF(LAG(revenue) OVER (PARTITION BY channel_name ORDER BY yr),0)-1,3) AS revenue_yoy
FROM (
  SELECT channel_name, EXTRACT(YEAR FROM spend_month) AS yr,
         SUM(cost) AS cost, SUM(revenue) AS revenue
  FROM v_channel_roi_monthly GROUP BY channel_name, EXTRACT(YEAR FROM spend_month)
);

-- Cost to acquire a donor, and 3-year value of donors by acquisition channel
-- (first-touch donor value, as opposed to just gift-level attribution in v_channel_roi_summary)
CREATE OR REPLACE VIEW v_acquisition_channel_value AS
WITH acq AS (
  SELECT d.acquisition_channel_id AS channel_id,
         COUNT(*) AS donors_acquired,
         SUM(x.amt) AS donor_lifetime_value
  FROM donors d
  JOIN (SELECT donor_id, SUM(gift_amount) amt FROM gifts GROUP BY donor_id) x ON x.donor_id = d.donor_id
  GROUP BY d.acquisition_channel_id
)
SELECT c.channel_name, a.donors_acquired,
       ROUND(sp.total_spend/a.donors_acquired,2)       AS cost_per_donor_acquired,
       ROUND(a.donor_lifetime_value/a.donors_acquired,2) AS avg_donor_ltv,
       ROUND((a.donor_lifetime_value-sp.total_spend)/sp.total_spend,2) AS acquisition_roi
FROM acq a
JOIN channels c ON c.channel_id = a.channel_id
JOIN (SELECT channel_id, SUM(spend_amount) total_spend FROM marketing_spend GROUP BY channel_id) sp
  ON sp.channel_id = a.channel_id;

-- Export tables for Tableau (materialize so the extract is fast & stable)
CREATE TABLE tbl_donor_rfm        AS SELECT * FROM v_donor_rfm;
CREATE TABLE tbl_midlevel_risk    AS SELECT * FROM v_midlevel_churn_risk;
CREATE TABLE tbl_channel_monthly  AS SELECT * FROM v_channel_roi_monthly;
CREATE TABLE tbl_channel_summary  AS SELECT * FROM v_channel_roi_summary;
CREATE TABLE tbl_channel_yearly   AS SELECT * FROM v_channel_roi_yearly;
CREATE TABLE tbl_acq_value        AS SELECT * FROM v_acquisition_channel_value;
