# Pairing Benchmark Delta: `baseline-wand-116c985__deepseek-exl3-2.5bpw` vs `candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw`

- **Experiment:** WARNING: BOTH HARNESS AND MODEL VARIED (confounded comparison)
- **Suite:** `depot-bench-v1` (`04523da03ea0`)
- **Baseline:** `baseline-wand-116c985__deepseek-exl3-2.5bpw` (`2026-12-14T23:07:01Z`) — harness `wand-116c985`, model `deepseek-v4.1-flash-1017/exl3-2.5bpw` (tensorfold-0.7.5, `spark,flare`)
- **Candidate:** `candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw` (`2026-12-15T06:29:06Z`) — harness `wand-116c985-hb3`, model `deepseek-v4.1-flash-1214-p1/exl3-2.9bpw` (tensorfold-0.7.5, `spark,flare`)
- **Harness diffs:** `hat_sha256`: `56e951c2a2896c1fa20027236cb8f997f19d5239b47ddbc043599bc1fffe1dcb` -> `2a9fd7f4fdfcf101da3bb056dbe318bd26d2fc274d385f81a6da19814765914c`, `depot_commit`: `96f92d7` -> `a77b828`
- **Model diffs:** `catalog_model`: `coder` -> `dsv41-flash-1214`, `recipe`: `deepseek-v4.1-flash-1017` -> `deepseek-v4.1-flash-1214-p1`, `variant`: `exl3-2.5bpw` -> `exl3-2.9bpw`

## T1–T3 — Agentic Depot Slices (Pinned Harness)

| Task | Metric | Baseline (`baseline-wand-116c985__deepseek-exl3-2.5bpw`) | Candidate (`candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw`) | Delta |
|---|---|---:|---:|---|
| **T1** | Oracle Pass | PASS | PASS | unchanged |
| T1 | `smoke_e2e.sh` | 79/79 | 79/79 | 0 |
| T1 | Wall time (s) | 1085.1s | 783.0s | -302.0s (-27.8%) [better] |
| T1 | Rounds | 69 | 33 | -36 (-52.2%) [better] |
| T1 | Compile errors | 2 | 3 | +1 (+50.0%) [worse] |
| T1 | `Files::edit` misses | 0 | 1 | +1 [worse] |
| T1 | `Toolchain::doc` calls | 9 | 0 | -9 (-100.0%) [better] |
| T1 | Output tokens | 73,035 | 47,791 | -25244 (-34.6%) [better] |
| T1 | Effective tok/s | 67.3 | 61.0 | -6.3 tok/s (-9.3%) [worse] |
| **T2** | Oracle Pass | PASS | PASS | unchanged |
| T2 | `smoke_e2e.sh` | 79/79 | 79/79 | 0 |
| T2 | Wall time (s) | 1764.1s | 1456.6s | -307.5s (-17.4%) [better] |
| T2 | Rounds | 135 | 75 | -60 (-44.4%) [better] |
| T2 | Compile errors | 13 | 2 | -11 (-84.6%) [better] |
| T2 | `Files::edit` misses | 2 | 1 | -1 (-50.0%) [better] |
| T2 | `Toolchain::doc` calls | 21 | 24 | +3 (+14.3%) [worse] |
| T2 | Output tokens | 127,927 | 90,281 | -37646 (-29.4%) [better] |
| T2 | Effective tok/s | 72.5 | 62.0 | -10.5 tok/s (-14.5%) [worse] |
| **T3** | Oracle Pass | PASS | PASS | unchanged |
| T3 | `smoke_e2e.sh` | 79/79 | 79/79 | 0 |
| T3 | Wall time (s) | 813.5s | 952.2s | +138.8s (+17.1%) [worse] |
| T3 | Rounds | 60 | 54 | -6 (-10.0%) [better] |
| T3 | Compile errors | 2 | 6 | +4 (+200.0%) [worse] |
| T3 | `Files::edit` misses | 0 | 0 | 0 |
| T3 | `Toolchain::doc` calls | 11 | 13 | +2 (+18.2%) [worse] |
| T3 | Output tokens | 55,567 | 57,125 | +1558 (+2.8%) [worse] |
| T3 | Effective tok/s | 68.3 | 60.0 | -8.3 tok/s (-12.2%) [worse] |
