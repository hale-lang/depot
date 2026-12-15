# Pairing Scorecard: `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw`

- **Run ID:** `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw__20261215-035146Z` (2026-12-15T03:51:47Z)
- **Suite:** `depot-bench-v1` (`04523da03ea0`)
- **Harness (pinned):** `wand-116c985` (`wand-agent` `6366094026d0`, workflow `bare`, `hale 0.44.0`, hat `hale` `56e951c2a289`, depot `96f92d7` `2edf983c05eb`)
- **Model:** `coding` -> `dsv41-flash-1214` (`deepseek-v4.1-flash-1214-p1` / `exl3-2.9bpw` on `tensorfold-0.7.5` · nodes `spark,flare`)
- **Single-Model Purity:** **VERIFIED 100% (0 side-model calls)**

## Agentic Tasks (`T1`–`T3`)
| Task | Pass | `smoke_e2e` | `verify` | Seam | Wall | Rounds | Compile Errs | Edit Misses | `doc` | Out Tok | Eff. tok/s | LOC |
|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **T1** | PASS | 79/79 | 0 findings | OK | 877.7s | 59 | 8/24 | 0 | 3 | 54,196 | 61.7 | 879 |
| **T2** | FAIL | 0/79 | FAIL | OK | 2402.0s | 55 | 0 | 0 | 32 | 159,491 | 66.4 | 0 |
| **T3** | PASS | 79/79 | 0 findings | OK | 735.5s | 50 | 1/20 | 0 | 11 | 47,272 | 64.3 | 810 |
| **Total** | **2/3** | **158/237** | **check** | — | **4015.2s** | **164** | **9/44** | **0** | **46** | **260,959** | **65.0** | **1689** |
