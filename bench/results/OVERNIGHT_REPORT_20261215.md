# Overnight Benchmark & Verification Report (2026-12-15)

Controlled, **100% pure single-model** (`bare` workflow, `single_model_verified: true`, zero side-model calls) evaluation across `depot-bench-v1` (`T1-catalog`, `T2-backends`, `T3-integrate`; each graded by seam integrity + `hale test` + `hale verify` `0 findings` + `hale fleet check` + `79/79` `smoke_e2e.sh`) on `wand-116c985` binaries + `hale 0.44.0`.

---

## 1. Full 4-Way Matrix (`T1` + `T2` + `T3`)

| Pairing | Hardware | Handbook | Pass | Wall Time | Rounds | Out Tok | Toolchain Errs | Edit Miss | `doc` | Eff. t/s | LOC |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`deepseek-v4.1-flash-1017` (`exl3-2.5bpw`)** | `2x spark` | v2.2 (`96f92d7`) | `3/3` | `61m03s` (`3,662.6s`) | `264` | `256,529` | `17/92` (`81.5%`) | `2` | `41` | `70.0` | `3,002` |
| **`deepseek-v4.1-flash-1214-p1` (`exl3-2.9bpw`)** *(passing\*)* | `2x spark` | v2.2 (`96f92d7`) | `3/3` (`3/4` att.) | `53m53s` (`3,233.4s`) | `180` | `209,339` | `12/64` (`81.3%`) | `0` | `28` | `64.7` | `2,653` |
| **`deepseek-v4.1-flash-1214-p1` (`exl3-2.9bpw`)** | `2x spark` | **v3.0 (`a77b828`)** | **`3/3` (1st try)** | `53m12s` (`3,191.9s`) | `162` | `195,197` | **`11/55` (`80.0%`)** | `2` | `37` | `61.2` | `3,057` |
| **`qwen4-35b-a3b` (`gguf-q8_0`)** *(+ PR #327)* | **`1x spark` (`ember`)** | **v3.0 (`a77b828`)** | **`3/3` (1st try)** | **`42m41s` (`2,561.2s`)** | **`147`** | **`107,431`** | `16/39` (`59.0%`) | `1` | `29` | `41.9` | **`2,159`** |

*\*Under Handbook v2.2, `1214-p1 / 2.9bpw` timed out on `T2` Run 1 (`40m02s`, `0 LOC`, `159.5k` out tok, `p90 = 11,234` pre-write CoT stall) and passed `T2` on retry (`27m00s`, `71` rds).*

---

## 2. Per-Task Breakdown

### `T1-catalog` (Stateful `@sealed` `@form(hashmap)` domain + persistence + `closure`)
| Pairing | Wall | Rounds | Out Tok | Errs | `doc` | LOC |
|---|---:|---:|---:|---:|---:|---:|
| `1017 / 2.5bpw` (v2.2) | `18m05s` | `69` | `73,035` | `2/21` | `9` | `1,095` |
| `1214-p1 / 2.9bpw` (v2.2) | `14m38s` | `59` | `54,196` | `8/24` | `3` | `879` |
| `1214-p1 / 2.9bpw` (v3.0) | `13m03s` | **`33`** | `47,791` | `3/12` | **`0`** | `1,187` |
| **`qwen4-35b / q8_0` (v3.0, 1x Spark)** | **`12m09s`** | `39` | **`30,340`** | `6/13` | `9` | **`851`** |

### `T2-backends` (LocalFs + NAS mount-sentinel atomic staging + S3 SigV4 `Credential.reveal_text()`)
| Pairing | Pass | Wall | Rounds | Out Tok | `p90` Out | Errs | LOC |
|---|---|---:|---:|---:|---:|---:|---:|
| `1017 / 2.5bpw` (v2.2) | PASS | `29m24s` | `135` | `127,927` | `2,667` | `13/50` | `1,102` |
| `1214-p1 / 2.9bpw` (v2.2 Run 1) | TIMEOUT | `40m02s` | `55` | `159,491` | `11,234` | `0` | `0` |
| `1214-p1 / 2.9bpw` (v2.2 Retry) | PASS | `27m00s` | `71` | `107,871` | `3,347` | `3/20` | `964` |
| `1214-p1 / 2.9bpw` (v3.0) | **PASS (1st try)** | `24m17s` | `75` | `90,281` | **`2,016`** | **`2/28`** | `964` |
| **`qwen4-35b / q8_0` (v3.0, 1x Spark)** | **PASS (1st try)** | **`23m05s`** | **`68`** | **`60,180`** | **`1,118`** | `7/16` | **`723`** |

### `T3-integrate` (`router/` + `gateway/` `main locus` + `claims` + `fleet/`)
| Pairing | Wall | Rounds | Out Tok | Errs | `doc` | LOC |
|---|---:|---:|---:|---:|---:|---:|
| `1017 / 2.5bpw` (v2.2) | `13m34s` | `60` | `55,567` | `2/21` | `11` | `805` |
| `1214-p1 / 2.9bpw` (v2.2) | `12m16s` | `50` | `47,272` | **`1/20`** | `11` | `810` |
| `1214-p1 / 2.9bpw` (v3.0) | `15m52s` | `54` | `57,125` | `6/15` | `13` | `906` |
| **`qwen4-35b / q8_0` (v3.0, 1x Spark)** | **`7m28s`** | **`40`** | **`16,911`** | `3/10` | **`8`** | **`585`** |

---

## 3. Headline Engineering Takeaways

1. **Handbook v3.0 (`a77b828`) directly solved `T2`'s failure mode (`HARNESS DELTA`, same model `1214-p1 / 2.9bpw`):**
   - On `T2`, `1214-p1` immediately read the brand-new `handbook/topics/systems-and-secrets.md` and `handbook/recipes/systems/client/client.hl` first — dropping its `p90` per-round output from **`11,234` → `2,016` (-82%)**, cutting output tokens **-43.4%** (`159.5k` → `90.3k`), and turning a 40m timeout into a first-try **`24m17s` PASS with only `2/28` compile errors (`92.9%` pass rate)**.
   - On `T1`, Handbook v3.0 slashed rounds **-44.1%** (`59` → `33`), compile errors **-62.5%** (`8` → `3`), and **`Toolchain::doc` calls to `0`** (100% self-contained from the handbook).
2. **Single-Spark Qwen 4 (`qwen4-35b-a3b / gguf-q8_0` on `ember`) is a revelation once PR #327 + Handbook v3.0 are in place:**
   - **Zero `[V-1]` empty stops across all 147 rounds** (`T1` crossed a `16,292`-token round, `T2` crossed a `15,258`-token round — both right inside the old `11.4k–17.4k` `<|endoftext|>` cut zone!).
   - Beat `2x spark` DeepSeek v4.1 2.9bpw in wall time on **every single task** (`42m41s` vs `53m12s`, **-19.8% faster on half the GPUs**) by emitting **45% fewer output tokens** (`107k` vs `195k`) and **29% tighter code** (`2,159` vs `3,057` LOC).
   - **Tradeoff (`3x Qwen 4` vs `1x DeepSeek + 1x Qwen 4`):** Qwen 4 is dramatically leaner, faster per-task, and scales 3x across 3 Sparks (`3x` independent lanes, each beating a 2-Spark DeepSeek lane on wall time!), while DeepSeek v4.1 2.9bpw has a higher single-shot compiler accuracy (`80%` vs `59%` toolchain pass rate), making it stronger when a problem needs deep first-try reasoning on unfamiliar specs.

---

## 4. Source Scorecards & Delta Reports
- `baseline-wand-116c985__deepseek-exl3-2.5bpw__20261214-230700Z.json`
- `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw__20261215-035146Z.json`
- `candidate-wand-116c985__dsv41-flash-1214-exl3-2.9bpw-t2-retry__20261215-050303Z.json`
- `candidate-wand-116c985-hb3__dsv41-flash-1214-exl3-2.9bpw__20261215-062906Z.json`
- `verify-v1-wand-116c985-hb3__qwen4-35b-q8__20261215-064639Z.json`
- `candidate-wand-116c985-hb3__qwen4-35b-q8-t2t3__20261215-072635Z.json`
- `delta-handbook-v2.2_vs_v3.0__dsv41-1214-2.9bpw.md`
- `delta-baseline-1017-v2.2_vs_1214-v3.0.md`
