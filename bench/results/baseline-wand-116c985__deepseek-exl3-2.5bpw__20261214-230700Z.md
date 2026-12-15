# Pairing Scorecard: `baseline-wand-116c985__deepseek-exl3-2.5bpw`

- **Run ID:** `baseline-wand-116c985__deepseek-exl3-2.5bpw__20261214-230700Z` (2026-12-14T23:07:01Z)
- **Suite:** `depot-bench-v1` (`04523da03ea0`)
- **Harness (pinned):** `wand-116c985` (`wand-agent` `6366094026d0`, workflow `bare`, `hale 0.44.0`, hat `hale` `56e951c2a289`, depot `96f92d7` `2edf983c05eb`)
- **Model:** `coding` -> `coder` (`deepseek-v4.1-flash-1017` / `exl3-2.5bpw` on `tensorfold-0.7.5` · nodes `spark,flare`)
- **Single-Model Purity:** **VERIFIED 100% (0 side-model calls)**

## Agentic Tasks (`T1`–`T3`)
| Task | Pass | `smoke_e2e` | `verify` | Seam | Wall | Rounds | Compile Errs | Edit Misses | `doc` | Out Tok | Eff. tok/s | LOC |
|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **T1** | PASS | 79/79 | 0 findings | OK | 1085.1s | 69 | 2/21 | 0 | 9 | 73,035 | 67.3 | 1095 |
| **T2** | PASS | 79/79 | 0 findings | OK | 1764.1s | 135 | 13/50 | 2 | 21 | 127,927 | 72.5 | 1102 |
| **T3** | PASS | 79/79 | 0 findings | OK | 813.5s | 60 | 2/21 | 0 | 11 | 55,567 | 68.3 | 805 |
| **Total** | **3/3** | **237/237** | **all 0** | — | **3662.6s** | **264** | **17/92** | **2** | **41** | **256,529** | **70.0** | **3002** |
