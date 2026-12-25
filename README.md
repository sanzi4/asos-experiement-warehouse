# asos-experiement-warehouse
Investigated the ASOS Digital Experiment Dataset 

# Analysis Plan
  1. How reliable are significance calls across 78 real experiments, and how much does stopping at the first significant look inflate them?


# Data
Source: ASOS Digital Experiments Dataset by Liu, Cardoso, Couturier and McCoy, licensed CC BY 4.0
Size: 24,153 snapshots from 78 experiments, covering 4 anonymized metrics
Grain: cumulative summary statistics over time (count, mean, variance) for control and treatment

# Method
1. Data Validation: row counts, null, duplication
2. Welch Z-test: compares the treatment and control group from mean, count and variance
3. Confidence Interval
4. Benjamini-Hochberg
5. Sample ratio mismatch
6. A/A Simulation
7. Peeking Analysis

Planned rules: alpha = 0.05 for at least 100 users per arm

# Limitation:
Summary statistics only. With no user-level rows I cannot segment users, handle outliers, bootstrap, or apply variance reduction such as CUPED.
Normal approximation. The z-test assumes sample means are roughly normal. I require at least 100 users per arm, but metric 4 is right-skewed and the count metrics can be sparse, so intervals near that threshold may be unreliable
Anonymized metrics. Results cannot be tied to revenue or other business value, so "significant" does not mean "important."
Secondary analysis. I did not design or run these experiments. Hypotheses, intended traffic splits and stopping rules are undocumented, so sample ratio checks flag anomalies rather than prove bugs, and I cannot tell which experiments were meant to be monitored sequentially.
Multiple-testing assumptions. Benjamini-Hochberg controls the false discovery rate across all comparisons together, not within each experiment, and assumes independent or positively dependent tests. Metrics within one experiment are likely positively correlated, which is plausible but unproven. The count of tests is also my own choice.

# Tools:
Snowflake, SQL, Python
