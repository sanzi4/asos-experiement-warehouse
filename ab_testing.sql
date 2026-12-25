/*
Exploratory Stage:
    - Describe the asos-experiment warehouse dataset. Understand the column names, data types, if it is a primary key, and if it contains null values
    - Understand the number of rows and experiements in the table
    - columns with the last var 'c' is the control group and 't' is the treatment group
*/
DESCRIBE TABLE ASOS.PUBLIC.ASOS_DIGITAL_EXPERIEMENTS;

SELECT COUNT(*) AS row_count,
       COUNT(DISTINCT experiment_id) AS experiments
FROM ASOS.PUBLIC.ASOS_DIGITAL_EXPERIEMENTS;

SELECT * FROM ASOS.PUBLIC.ASOS_DIGITAL_EXPERIEMENTS LIMIT 5;

/*
Create a table to insert our hypothesis of exploring the public ASOS A/B testing
*/
CREATE OR REPLACE TABLE experiments_db.analytics.analysis_plan (
    plan_id               VARCHAR,
    question              VARCHAR,
    unit_of_analysis      VARCHAR,
    final_snapshot_rule   VARCHAR,
    primary_test          VARCHAR,
    alpha                 FLOAT,
    min_users_per_arm     NUMBER,
    multiple_testing      VARCHAR,
    peeking_definition    VARCHAR,
    known_limits          VARCHAR,
    created_at            TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

INSERT INTO experiments_db.analytics.analysis_plan
  (plan_id, question, unit_of_analysis, final_snapshot_rule, primary_test,
   alpha, min_users_per_arm, multiple_testing, peeking_definition, known_limits)
VALUES (
  'asos_v1',
  'How reliable are significance calls across 78 real experiments, and how much does stopping at the first significant look inflate them?',
  'one experiment x variant x metric (treatment vs control)',
  'latest snapshot (largest time_since_start) with at least min_users_per_arm in both arms',
  'Welch z-test from summary statistics (count, mean, variance); two-sided',
  0.05,
  100,
  'Benjamini-Hochberg across all experiment x variant x metric tests',
  'a test counts as peeked-significant if p < alpha at ANY snapshot meeting the minimum sample rule',
  'summary statistics only: no user-level rows, no covariates, intended allocation not documented, snapshots are cumulative and therefore correlated'
);


-- Develop a helper function to two-sided p-value function in Python environment 

SELECT DISTINCT runtime_version
FROM snowflake.information_schema.packages
WHERE language = 'python'
  AND runtime_version IS NOT NULL
ORDER BY runtime_version;


CREATE OR REPLACE FUNCTION experiments_db.analytics.two_sided_p(z FLOAT)
RETURNS FLOAT
LANGUAGE PYTHON
runtime_version = 3.12
HANDLER = 'TwosidedP'
as $$ 
import math 
def TwosidedP(z):
    if z is None: return None 
    return math.erfc(abs(z) / math.sqrt(2))
$$;

-- Validation that the twosidedp function works as expected 
SELECT experiments_db.analytics.two_sided_p(1.96) AS p_as_1_96;
SELECT experiments_db.analytics.two_sided_p(0) AS p_as_0;

-- Create a staging view to call for analysis later on without touching the raw table
CREATE OR REPLACE VIEW experiments_db.staging.stg_checkpoints AS 
SELECT
  TRIM(experiment_id)          AS experiment_id,
  variant_id::VARCHAR          AS variant_id,
  metric_id::NUMBER            AS metric_id,
  time_since_start::FLOAT      AS time_since_start,
  count_c::NUMBER              AS count_c,
  mean_c::FLOAT                AS mean_c,
  variance_c::FLOAT            AS variance_c,
  count_t::NUMBER              AS count_t,
  mean_t::FLOAT                AS mean_t,
  variance_t::FLOAT            AS variance_t
FROM ASOS.PUBLIC.ASOS_DIGITAL_EXPERIEMENTS;

-- check the shape for records, experiements, comparisions and metric
SELECT 
    COUNT(*) as row_loaded, 
    COUNT(DISTINCT experiment_id) as experiments,
    COUNT(DISTINCT experiment_id || '|' || variant_id) as comparisons,
    COUNT(DISTINCT metric_id) as metric
FROM experiments_db.staging.stg_checkpoints;

/*
Validate the data
    1. Check if there are null values, duplicate values, cumulative counts never decrease
*/

SELECT 
    COUNT_IF(metric_id is null) as null_metric, 
    COUNT_IF(time_since_start is null) as null_time_to_start,
    COUNT_IF(count_c is null or count_t is null) as time_counts,
    COUNT_IF(mean_c is null or mean_t is null) as time_means,
    COUNT_IF(variance_c is null or variance_t is null) as time_variances
FROM experiments_db.staging.stg_checkpoints; 

SELECT experiment_id, variant_id, metric_id, time_since_start, COUNT(*) AS n_rows
FROM experiments_db.staging.stg_checkpoints
GROUP BY experiment_id, variant_id, metric_id, time_since_start
HAVING COUNT(*) > 1;

SELECT 
    COUNT_IF(variance_c < 0 OR variance_t < 0) AS negative_variances,
    COUNT_IF(count_c <= 0 OR count_t <= 0) AS negative_counts
FROM experiments_db.staging.stg_checkpoints;

WITH x AS (
  SELECT *,
    LAG(count_c) OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_c,
    LAG(count_t) OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_t
  FROM experiments_db.staging.stg_checkpoints)
SELECT COUNT_IF(count_c < prev_c) AS control_count_decreases,
       COUNT_IF(count_t < prev_t) AS treatment_count_decreases
FROM x;


WITH x AS (
  SELECT *,
    LAG(count_t) OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_t,
    LAG(count_c)  OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_c,
    LAG(time_since_start) OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_time
  FROM experiments_db.staging.stg_checkpoints)
SELECT experiment_id, variant_id, metric_id,
       prev_time, time_since_start,
       prev_t, count_t, count_t - prev_t AS change_t,
       ROUND(100 * (count_t - prev_t) / NULLIF(prev_t, 0), 2) AS pct_change_t,
       prev_c, count_c
FROM x
WHERE count_t < prev_t
ORDER BY pct_change_t;

SELECT experiment_id, variant_id, metric_id,
       MAX(count_t) AS max_count_t,
       MAX_BY(count_t, time_since_start) AS final_count_t
FROM experiments_db.staging.stg_checkpoints
GROUP BY experiment_id, variant_id, metric_id
HAVING final_count_t < max_count_t;


---Primary Analysis

CREATE SCHEMA IF NOT EXISTS EXPERIMENTS_DB.analytics;

CREATE OR REPLACE TABLE experiments_db.analytics.flagged_series AS 
WITH X AS (
    SELECT 
        experiment_id, 
        variant_id, 
        metric_id, 
        count_t,
        LAG(count_t) OVER (PARTITION BY experiment_id, variant_id, metric_id ORDER BY time_since_start) AS prev_t
    FROM experiments_db.staging.stg_checkpoints
)

SELECT DISTINCT experiment_id, variant_id, metric_id
FROM x
WHERE count_t < prev_t;
select * from experiments_db.analytics.flagged_series;

SELECT 
    COUNT(*) as rows_checked, 
    COUNT_IF(ABS(variance_t - mean_t*(1-mean_t)) > 0.05 * mean_t * (1-mean_t)) as far_from_bernoulli
FROM experiments_db.staging.stg_checkpoints
WHERE metric_id = 1 AND count_t >= 100 AND mean_t BETWEEN 0.001 AND 0.999;

WITH latest AS (
    SELECT * 
    FROM experiments_db.staging.stg_checkpoints
    QUALIFY ROW_NUMBER() OVER (PARTITION BY experiment_id, variant_id, metric_id
                                ORDER BY time_since_start DESC) = 1)
SELECT 
    experiment_id,
    variant_id,
    metric_id,
    count_c,
    count_t,
    POWER(count_t - count_c, 2) / (count_t + count_c) AS chi_sq,
    experiments_db.analytics.two_sided_p(SQRT(POWER(count_t - count_c, 2) / (count_t + count_c))) AS srm_p
FROM latest
WHERE count_c + count_t > 0
ORDER BY srm_p


CREATE OR REPLACE TABLE experiments_db.analytics.snapshot_tests AS
WITH base AS
(
    SELECT 
        *,
        mean_t - mean_c AS diff,
        SQRT(variance_t / count_t + variance_c / count_c) AS se
    FROM experiments_db.staging.stg_checkpoints
    WHERE count_c >= 100 AND count_t >= 100 AND variance_c > 0 AND variance_t >0
)
SELECT
    experiment_id, 
    variant_id,
    metric_id,
    time_since_start,
    count_c,
    count_t,
    mean_c,
    mean_t, 
    variance_c, 
    variance_t, 
    diff,
    diff/NULLIF(mean_c, 0) AS rel_lift,
    se,
    diff - 1.96 * se AS ci_low,
    diff + 1.96 * se AS ci_high,
    diff/se AS z,
    experiments_db.analytics.two_sided_p(diff/se) AS p_value,
    row_number() over (partition by experiment_id, variant_id, metric_id order by time_since_start desc) as rn_desc  
FROM base;


select *
from experiments_db.staging.stg_checkpoints
limit 100;

-- SNAPSHOT USING Benjamini-Hochberg adjusted p-values
CREATE OR REPLACE TABLE experiments_db.analytics.final_results AS 
WITH f AS (SELECT * FROM experiments_db.analytics.snapshot_tests  WHERE rn_desc = 1),
ranked AS (
    SELECT *, 
        row_number() over (order by p_value) as rnk,
        count(*) over() as m
    FROM f
),
adj AS (
    SELECT *,
    LEAST(1, MIN(p_value * m/rnk) over (order by rnk desc rows between unbounded preceding and current row)) as p_bh
    FROM ranked)
SELECT 
    *, 
    IFF(p_value < 0.05, 1, 0) as sig_raw,  
    IFF(p_bh < 0.05, 1, 0) as sig_bh
FROM adj;

select * from experiments_db.analytics.final_results;

SELECT 
    metric_id,
    COUNT(*) AS test_rows,
    SUM(SIG_RAW) AS significant_raw,
    SUM(SIG_BH) AS significant_after_bh,
    ROUND(100 * AVG(SIG_RAW), 1) AS pct_significant_raw,
    ROUND(100 * AVG(SIG_BH), 1) AS pct_significant_after_bh
FROM experiments_db.analytics.final_results
GROUP BY METRIC_ID
ORDER BY METRIC_ID;

SELECT experiment_id, variant_id, metric_id, count_c, count_t,
       ROUND(rel_lift, 4) AS rel_lift, ROUND(ci_low, 6) AS ci_low,
       ROUND(ci_high, 6) AS ci_high, ROUND(p_value, 6) AS p_value, sig_bh
FROM experiments_db.analytics.final_results
ORDER BY ABS(rel_lift) DESC NULLS LAST
LIMIT 20;


-- validation check to check if sql computation matched python
(SELECT experiment_id, variant_id, metric_id, count_c, count_t, mean_c, mean_t, variance_c, variance_t, z, p_value
FROM experiments_db.analytics.final_results 
ORDER BY p_value
LIMIT 1)
union all
(SELECT experiment_id, variant_id, metric_id, count_c, count_t, mean_c, mean_t, variance_c, variance_t, z, p_value
FROM experiments_db.analytics.final_results 
ORDER BY ABS(p_value - 0.05) LIMIT 1)
union all
(SELECT experiment_id, variant_id, metric_id, count_c, count_t, mean_c, mean_t, variance_c, variance_t, z, p_value
FROM experiments_db.analytics.final_results 
ORDER BY p_value desc
LIMIT 1);


SELECT
    metric_id,
    COUNT(*) AS Sizes,
    SUM(sig_raw) AS SignificanceRaw,
    SUM(sig_bh) AS Significanceafteradjustments
FROM experiments_db.analytics.final_results
GROUP BY metric_id
ORDER BY metric_id;


-- Slice the experiments
SELECT 
    metric_id, 
    floor(p_value * 20)/20 as p_value_bin_start,
    count(*) as test
FROM experiments_db.analytics.final_results
GROUP BY metric_id, floor(p_value * 20)/20
ORDER BY metric_id, p_value_bin_start;

WITH t AS (
  SELECT *, NTILE(4) OVER (ORDER BY LEAST(count_c, count_t)) AS size_tier
  FROM experiments_db.analytics.final_results)
SELECT size_tier, COUNT(*) AS tests,
       MIN(LEAST(count_c, count_t)) AS min_arm_size,
       ROUND(100 * AVG(sig_raw), 1) AS pct_sig_raw,
       ROUND(100 * AVG(sig_bh), 1)  AS pct_sig_bh,
       ROUND(MEDIAN(ABS(rel_lift)), 4) AS median_abs_rel_lift
FROM t GROUP BY size_tier ORDER BY size_tier;

WITH t AS (
  SELECT *, NTILE(4) OVER (ORDER BY LEAST(count_c, count_t)) AS size_tier
  FROM experiments_db.analytics.final_results)
SELECT size_tier, COUNT(*) AS tests,
       MIN(LEAST(count_c, count_t)) AS min_arm_size,
       ROUND(100 * AVG(sig_raw), 1) AS pct_sig_raw,
       ROUND(100 * AVG(sig_bh), 1)  AS pct_sig_bh,
       ROUND(MEDIAN(ABS(rel_lift)), 4) AS median_abs_rel_lift
FROM t GROUP BY size_tier ORDER BY size_tier;

WITH t AS (
  SELECT *, NTILE(4) OVER (ORDER BY LEAST(count_c, count_t)) AS size_tier
  FROM experiments_db.analytics.final_results)
SELECT size_tier, COUNT(*) AS tests,
       MIN(LEAST(count_c, count_t)) AS min_arm_size,
       ROUND(100 * AVG(sig_raw), 1) AS pct_sig_raw,
       ROUND(100 * AVG(sig_bh), 1)  AS pct_sig_bh,
       ROUND(MEDIAN(ABS(rel_lift)), 4) AS median_abs_rel_lift
FROM t GROUP BY size_tier ORDER BY size_tier;


--Question: if a team had stopped at the first significant look, how often
  -- would it have declared a win that was not significant at the end?
   --------------------------------------------------------------------- */
WITH per AS (
  SELECT experiment_id, variant_id, metric_id,
         COUNT(*)                                          AS looks,
         MAX(IFF(p_value < 0.05, 1, 0))                    AS ever_sig,
         MAX(IFF(rn_desc = 1 AND p_value < 0.05, 1, 0))    AS final_sig,
         MIN(IFF(p_value < 0.05, time_since_start, NULL))  AS first_sig_time
  FROM experiments_db.analytics.snapshot_tests
  GROUP BY experiment_id, variant_id, metric_id)
SELECT metric_id,
       COUNT(*)                                            AS tests,
       ROUND(AVG(looks), 1)                                AS avg_looks,
       SUM(final_sig)                                      AS sig_at_end,
       SUM(ever_sig)                                       AS sig_at_any_look,
       SUM(IFF(ever_sig = 1 AND final_sig = 0, 1, 0))      AS sig_then_lost,
       ROUND(100 * SUM(ever_sig) / COUNT(*), 1)            AS pct_sig_at_any_look,
       ROUND(100 * SUM(final_sig) / COUNT(*), 1)           AS pct_sig_at_end
FROM per
GROUP BY metric_id
ORDER BY metric_id;

-- Understnad what did not survive the Bengjamini-Hochberg
SELECT COALESCE(TO_VARCHAR(metric_id), 'ALL') AS metric_id,
       COUNT(*)                               AS tests,
       SUM(sig_raw)                           AS sig_raw,
       SUM(sig_bh)                            AS sig_bh,
       ROUND(100 * (SUM(sig_raw) - SUM(sig_bh)) / NULLIF(SUM(sig_raw), 0), 1) AS pct_raw_wins_lost_after_bh
FROM experiments_db.analytics.final_results
GROUP BY ROLLUP (metric_id)
ORDER BY metric_id NULLS LAST;

WITH per AS (
  SELECT experiment_id, variant_id, metric_id,
         COUNT(*)                                       AS looks,
         MAX(IFF(p_value < 0.05, 1, 0))                 AS ever_sig,
         MAX(IFF(rn_desc = 1 AND p_value < 0.05, 1, 0)) AS final_sig
  FROM experiments_db.analytics.snapshot_tests
  GROUP BY experiment_id, variant_id, metric_id
  HAVING COUNT(*) >= 5)
SELECT COALESCE(TO_VARCHAR(metric_id), 'ALL') AS metric_id,
       COUNT(*)                               AS tests,
       SUM(ever_sig)                          AS sig_at_any_look,
       SUM(final_sig)                         AS sig_at_end,
       SUM(IFF(ever_sig = 1 AND final_sig = 0, 1, 0)) AS sig_then_lost,
       ROUND(100 * SUM(IFF(ever_sig = 1 AND final_sig = 0, 1, 0)) / NULLIF(SUM(ever_sig), 0), 1) AS pct_early_wins_lost
FROM per
GROUP BY ROLLUP (metric_id)
ORDER BY metric_id NULLS LAST;