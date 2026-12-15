# `depot/bench` — Pure Single-Model `(harness, model)` Pairing Benchmark

A controlled, repeatable benchmark suite with **strict single-model purity enforcement** (`single_model_verified: true`) so you can freeze the harness and measure true deltas across quantizations/checkpoints — or freeze the model and measure harness/hat improvements.

## Two Complementary Tracks (Zero Model Mixing)

| Track | Script | Harness Mode | What It Measures |
|---|---|---|---|
| **Track 1 — Pure Model** (`depot-model-bench-v1`) | `model_bench.py` | Direct `voice` API (no harness, zero side-models; verifies `voice.served` on every call) | Cold-prefill speed curve (`short`/`medium`/`long` × 3 repeats → p50 TTFT, prefill & decode `tok/s`), 5-item tool-call/escaping battery, and 7 cold-start Hale `0.44.0` tasks (`pass@1` & 1-turn compiler-repair `pass@2`, graded by `hale verify` `0 findings` + `hale run`) |
| **Track 2 — Pure Single-Model Agentic Pairing** (`depot-bench-v1`) | `run_eval.py` | Pinned `wand-agent` in **`bare`** workflow (`mode: chat`, `hat: hale`, NO planner, NO guard, NO ops, NO decision model — verifies 100% `main` single-model calls) | Clean-room multi-round `depot` slices (`T1-catalog`, `T2-backends`, `T3-integrate`), each graded by seam integrity + `hale test` + `hale verify` (`0 findings`) + `hale fleet check` + `smoke_e2e.sh` (`79/79`) |

## Quickstart

### 1. Pin a Verified Harness Snapshot (Zero Drift)
Copies `wand`, `wand-agent`, `wand-legs` and records SHA-256s alongside `hale --version`, the built-in `hale` hat, and `depot`'s git commit into gitignored `bench/pinned/<tag>/`:

```sh
/usr/bin/python3 bench/pin_harness.py
# -> bench/pinned/wand-<git_short>/manifest.json
```

### 2. Run Track 1 (Pure Single-Model, ~8–10 min)
```sh
/usr/bin/python3 bench/model_bench.py \
  --harness wand-116c985 \
  --model coding \
  --label baseline-deepseek-v4.1-exl3-2.5bpw \
  --repeats 3 --temperature 0.6 --top-p 0.95
```

### 3. Run Track 2 (Pure Single-Model Agentic `wand` Pairing, ~30–40 min)
```sh
/usr/bin/python3 bench/run_eval.py \
  --harness wand-116c985 \
  --model coding \
  --label baseline-deepseek-v4.1-exl3-2.5bpw \
  --tasks T1,T2,T3
```

### 4. Swap the Quant Against the **Same Pinned Harness** & Compare
Re-run steps 2 & 3 with `--label candidate-deepseek-new-quant`, then diff either track directly:

```sh
/usr/bin/python3 bench/compare.py \
  bench/results/model__baseline-*.json \
  bench/results/model__candidate-*.json \
  --out bench/results/diff-track1.md

/usr/bin/python3 bench/compare.py \
  bench/results/baseline-*.json \
  bench/results/candidate-*.json \
  --out bench/results/diff-track2.md
```

`compare.py` checks every pinned SHA-256 to prove whether only the model varied, only the harness varied, or both drifted.

## Anti-Cheat & Purity Guarantees
- **Single-model purity:** Track 1 verifies `voice.served` on every streaming call; Track 2 uses `wand`'s `bare` workflow (`default_workflow: "bare"`, `suggest_strength: 0`, all roles bound to the target model) and audits `.wand/calls/` + `b1.jsonl` to prove zero calls hit `guard`, `ops`, `planner`, or `decision`.
- **Anti-cheat workspaces:** Every Track 2 task copies `depot/` without `.git`, `.wand`, or `HANDBOOK_GAPS.md`, wipes the target seed files, initializes a fresh single-commit git repo, and locks `read_roots: ""`.
- **Full isolation:** `XDG_CONFIG_HOME` and `--agents-dir` live inside `bench/work/<run_id>/`, never touching `~/.config/wand/settings.json` or `~/.local/share/wand/agents/`.
