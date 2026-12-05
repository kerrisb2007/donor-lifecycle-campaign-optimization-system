-- =====================================================================
-- 02_rfm_and_churn.sql  |  RFM segmentation + mid-level churn-risk flag
-- As-of date is parameterized so results are reproducible.
-- =====================================================================

-- Business definitions:
--   Mid-level donor : lifetime average gift between $500 and $5,000 OR
--                     cumulative giving between $2,500 and $25,000 (policy-configurable)
--   Recency   : days since last gift (as of date)
--   Frequency : number of gifts in the trailing 36 months
--   Monetary  : total $ given in the trailing 36 months
--   Score 1-5 via NTILE (5 = best). Recency is inverted (recent = 5).

CREATE OR REPLACE VIEW v_donor_rfm AS
WITH params AS (
  SELECT DATE '2026-10-27' AS as_of FROM dual
),
base AS (
  SELECT g.donor_id,
         MAX(g.gift_date)                                         AS last_gift_date,
         MIN(g.gift_date)                                         AS first_gift_date,
         COUNT(*)                                                 AS lifetime_gifts,
         SUM(g.gift_amount)                                       AS lifetime_amount,
         AVG(g.gift_amount)                                       AS avg_gift,
         SUM(CASE WHEN g.gift_date >  ADD_MONTHS(p.as_of,-36) THEN 1 ELSE 0 END)           AS freq_36m,
         SUM(CASE WHEN g.gift_date >  ADD_MONTHS(p.as_of,-36) THEN g.gift_amount ELSE 0 END) AS monetary_36m,
         SUM(CASE WHEN g.gift_date >  ADD_MONTHS(p.as_of,-12) THEN g.gift_amount ELSE 0 END) AS amt_last_12m,
         SUM(CASE WHEN g.gift_date >  ADD_MONTHS(p.as_of,-24)
                   AND g.gift_date <= ADD_MONTHS(p.as_of,-12) THEN g.gift_amount ELSE 0 END) AS amt_prior_12m,
         MAX(p.as_of)                                             AS as_of
  FROM gifts g CROSS JOIN params p
  GROUP BY g.donor_id
),
scored AS (
  SELECT b.*,
         (b.as_of - b.last_gift_date)                             AS recency_days,
         NTILE(5) OVER (ORDER BY (b.as_of - b.last_gift_date) DESC) AS r_score,  -- recent => 5
         NTILE(5) OVER (ORDER BY b.freq_36m)                      AS f_score,
         NTILE(5) OVER (ORDER BY b.monetary_36m)                  AS m_score
  FROM base b
)
SELECT s.*,
       (r_score*100 + f_score*10 + m_score)                       AS rfm_code,
       CASE
         WHEN r_score >= 4 AND f_score >= 4 AND m_score >= 4 THEN 'Champions'
         WHEN r_score >= 3 AND f_score >= 3                  THEN 'Loyal'
         WHEN r_score >= 4 AND f_score <= 2                  THEN 'New / Promising'
         WHEN r_score = 3                                    THEN 'Needs Attention'
         WHEN r_score <= 2 AND f_score >= 3 AND m_score >= 3 THEN 'At Risk (High Value)'
         WHEN r_score <= 2 AND f_score >= 3                  THEN 'At Risk'
         WHEN r_score = 1  AND f_score <= 2                  THEN 'Lost'
         ELSE 'Hibernating'
       END                                                         AS rfm_segment
FROM scored s;

-- ---------------------------------------------------------------------
--   Churn-risk flag : a mid-level donor with 2+ lifetime gifts and no gift in 270+ days.
--   Risk tiers      : 'High - still recoverable' (270-730 days since last gift) and
--                     'Lapsed - win-back' (over 730 days). Every flagged donor falls in one of the two.
--   Risk score      : 0-100, rules-based (recency, drop in giving, frequency, email opt-in, tenure).
--   Annual giving   : lifetime giving / years since first gift (minimum 1 year).
--   Recommended action : gift officer call or visit if lifetime giving >= $10,000; otherwise
--                     by grateful-patient status, then email opt-in.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_midlevel_churn_risk AS
SELECT d.donor_id,
       d.first_name || ' ' || d.last_name       AS donor_name,
       d.state,
       d.grateful_patient,
       d.acquisition_channel_id,
       r.rfm_segment, r.r_score, r.f_score, r.m_score,
       r.recency_days, r.lifetime_gifts,
       ROUND(r.lifetime_amount,2)               AS lifetime_amount,
       ROUND(r.avg_gift,2)                      AS avg_gift,
       ROUND(r.amt_last_12m,2)                  AS amt_last_12m,
       ROUND(r.amt_prior_12m,2)                 AS amt_prior_12m,
       ROUND(r.amt_last_12m + r.amt_prior_12m,2) AS giving_last_24m,
       ROUND(r.lifetime_amount /
             GREATEST(1, (r.as_of - r.first_gift_date) / 365.25),2) AS est_annual_giving,
       -- Risk score components (weights are documented assumptions)
       LEAST(100,
           CASE WHEN r.recency_days > 540 THEN 45
                WHEN r.recency_days > 365 THEN 35
                WHEN r.recency_days > 270 THEN 20
                ELSE 0 END
         + CASE WHEN r.amt_prior_12m > 0 AND r.amt_last_12m = 0 THEN 25
                WHEN r.amt_prior_12m > 0 AND r.amt_last_12m < 0.5*r.amt_prior_12m THEN 15
                ELSE 0 END
         + CASE WHEN r.f_score <= 2 THEN 15 WHEN r.f_score = 3 THEN 8 ELSE 0 END
         + CASE WHEN d.email_opt_in = 0 THEN 10 ELSE 0 END
         + CASE WHEN r.lifetime_gifts >= 4 AND r.recency_days > 365 THEN 5 ELSE 0 END
       )                                        AS churn_risk_score,
       -- Every row has recency >= 270 (see WHERE), so two tiers cover all cases
       CASE WHEN r.recency_days > 730 THEN 'Lapsed - win-back'
            ELSE 'High - still recoverable'
       END                                      AS risk_tier,
       CASE WHEN r.lifetime_amount >= 10000 THEN 'Gift officer call or visit + impact briefing'
            WHEN d.grateful_patient = 1     THEN 'Personal call from MGO + patient-story touchpoint'
            WHEN d.email_opt_in = 1         THEN 'Stewardship email series + impact report'
            ELSE 'Handwritten note + direct mail impact appeal' END AS recommended_action
FROM donors d
JOIN v_donor_rfm r ON r.donor_id = d.donor_id
WHERE (r.avg_gift BETWEEN 500 AND 5000 OR r.lifetime_amount BETWEEN 2500 AND 25000)
  AND r.lifetime_gifts >= 2                       -- must have a giving history to "churn"
  AND r.recency_days >= 270;                      -- no gift in 9+ months

-- Quick checks
-- SELECT rfm_segment, COUNT(*) donors, ROUND(SUM(lifetime_amount)) ltv
--   FROM v_donor_rfm GROUP BY rfm_segment ORDER BY ltv DESC;
-- SELECT risk_tier, COUNT(*), ROUND(SUM(lifetime_amount)) revenue_at_stake
--   FROM v_midlevel_churn_risk GROUP BY risk_tier;
-- SELECT * FROM v_midlevel_churn_risk ORDER BY churn_risk_score DESC, lifetime_amount DESC FETCH FIRST 25 ROWS ONLY;
