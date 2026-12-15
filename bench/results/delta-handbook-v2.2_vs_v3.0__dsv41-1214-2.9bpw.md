# Pairing Benchmark Delta: `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw` vs `candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw`

- **Experiment:** HARNESS DELTA (model strictly pinned)
- **Suite:** `depot-bench-v1` (`04523da03ea0`)
- **Baseline:** `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw` (`2026-12-15T03:51:47Z`) — harness `wand-116c985`, model `deepseek-v4.1-flash-1214-p1/exl3-2.9bpw` (tensorfold-0.7.5, `spark,flare`)
- **Candidate:** `candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw` (`2026-12-15T06:29:06Z`) — harness `wand-116c985-hb3`, model `deepseek-v4.1-flash-1214-p1/exl3-2.9bpw` (tensorfold-0.7.5, `spark,flare`)
- **Harness diffs:** `hat_sha256`: `56e951c2a2896c1fa20027236cb8f997f19d5239b47ddbc043599bc1fffe1dcb` -> `2a9fd7f4fdfcf101da3bb056dbe318bd26d2fc274d385f81a6da19814765914c`, `depot_commit`: `96f92d7` -> `a77b828`

## T1–T3 — Agentic Depot Slices (Pinned Harness)

| Task | Metric | Baseline (`candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw`) | Candidate (`candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw`) | Delta |
|---|---|---:|---:|---|
| **T1** | Oracle Pass | PASS | PASS | unchanged |
| T1 | `smoke_e2e.sh` | 79/79 | 79/79 | 0 |
| T1 | Wall time (s) | 877.7s | 783.0s | -94.7s (-10.8%) [better] |
| T1 | Rounds | 59 | 33 | -26 (-44.1%) [better] |
| T1 | Compile errors | 8 | 3 | -5 (-62.5%) [better] |
| T1 | `Files::edit` misses | 0 | 1 | +1 [worse] |
| T1 | `Toolchain::doc` calls | 3 | 0 | -3 (-100.0%) [better] |
| T1 | Output tokens | 54,196 | 47,791 | -6405 (-11.8%) [better] |
| T1 | Effective tok/s | 61.7 | 61.0 | -0.7 tok/s (-1.1%) [worse] |
| **T2** | Oracle Pass | FAIL | PASS | IMPROVED |
| T2 | `smoke_e2e.sh` | 0/79 | 79/79 | +79 [better] |
| T2 | Wall time (s) | 2402.0s | 1456.6s | -945.4s (-39.4%) [better] |
| T2 | Rounds | 55 | 75 | +20 (+36.4%) [worse] |
| T2 | Compile errors | 0 | 2 | +2 [worse] |
| T2 | `Files::edit` misses | 0 | 1 | +1 [worse] |
| T2 | `Toolchain::doc` calls | 32 | 24 | -8 (-25.0%) [better] |
| T2 | Output tokens | 159,491 | 90,281 | -69210 (-43.4%) [better] |
| T2 | Effective tok/s | 66.4 | 62.0 | -4.4 tok/s (-6.7%) [worse] |
| **T3** | Oracle Pass | PASS | PASS | unchanged |
| T3 | `smoke_e2e.sh` | 79/79 | 79/79 | 0 |
| T3 | Wall time (s) | 735.5s | 952.2s | +216.7s (+29.5%) [worse] |
| T3 | Rounds | 50 | 54 | +4 (+8.0%) [worse] |
| T3 | Compile errors | 1 | 6 | +5 (+500.0%) [worse] |
| T3 | `Files::edit` misses | 0 | 0 | 0 |
| T3 | `Toolchain::doc` calls | 11 | 13 | +2 (+18.2%) [worse] |
| T3 | Output tokens | 47,272 | 57,125 | +9853 (+20.8%) [worse] |
| T3 | Effective tok/s | 64.3 | 60.0 | -4.3 tok/s (-6.7%) [worse] |
