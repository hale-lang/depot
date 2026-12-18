# Agent Feedback Loops: Hale + `wand` + Handbook vs. `anthropics/rattle`

- **Date:** 2026-12-18
- **Depot snapshot:** `af524fa` (`10,087` LOC Hale across 12 seeds: `5,170` src + `4,917` unit tests across 8 suites, 2 native binaries `gateway`/`node` + `fleet/`, 49 loci / 24 `@sealed`, 42 types, 4 unit types, 11 compiler-proven architectural claims in [`policy/law.hl`](../policy/law.hl), `0` `hale verify` findings, `262/262` live 2-node Docker+NATS E2E assertions in [`smoke_e2e.sh`](../smoke_e2e.sh))
- **Telemetry corpus:** 35 live `wand` sessions (`c1`–`c35`) on Depot (`2,637` LLM rounds, `199.8M` input / `3.52M` output tokens, `17.48h` total LLM inference time, `6,740` `guard`/`ops` safety-rail evaluations)
- **Comparison target:** [`anthropics/rattle`](https://github.com/anthropics/rattle) (`README.md`, `rattle/README.md`, `skills/rattle/SKILL.md`, `skills/rattle/references/large.md`, `skills/rattle/references/errors.md`)

---

## 1. Empirical Agent Feedback Loop Metrics (Depot `c1`–`c35`)

### Oracle Turnaround Latency

Strict single-command latencies from typed `wand` hands (`Toolchain::*`) and clean single-command `Ops::exec` invocations across `c1`–`c35` (with total corpus counts including compound shell invocations in parentheses):

| Feedback Oracle | Calls (`n`) | Median | p90 | Pass Rate | What It Catches |
|---|---:|---:|---:|---:|---|
| `Toolchain::doc` (embedded handbook) | 89 | **`0 ms`** | `0 ms` | 100.0% | Zero-latency idiom lookup |
| `Toolchain::doc` (local seed) | 30 | **`42 ms`** | `108 ms` | 100.0% | Sibling seed types & loci |
| `hale doc --sigs` | 7 *(11 all)* | **`112 ms`** | `213 ms` | 100.0% | Compact package header (replaces grepping) |
| `Toolchain::fmt` | 28 *(48 all)* | **`122 ms`** | `129 ms` | 100.0% | Canonical zero-config formatting |
| `Toolchain::doc` (stdlib) | 293 | **`158 ms`** | `221 ms` | 100.0% | Exact `std::*` signatures & effects |
| `Toolchain::check` | 37 *(81 all)* | **`211 ms`** | `414 ms` | 43.2% | Syntax, types, strong units, fallibility |
| `Toolchain::verify` | 40 *(191 all)* | **`419 ms`** | `631 ms` | 60.0% | Claims, `@sealed`, `@bounded_by`, bus, taint |
| `hale fleet check` | 2 *(22 all)* | **`560 ms`** | `612 ms` | 100.0% | Cross-binary bindings & fleet topology |
| `Toolchain::test` | 74 *(102 all)* | **`1.43 s`** | `2.24 s` | 67.6% | Compiled seed unit test suites |
| `hale check --matrix .` | 3 *(75 all)* | **`1.53 s`** | `1.63 s` | 90.7% *(all)* | Full repo + shared constitution matrix |
| `Toolchain::build` | 6 *(37 all)* | **`2.44 s`** | `3.56 s` | 100.0% *(89.2% all)* | Native optimized binary |
| `smoke_e2e.sh` (2-node Docker+NATS) | 30 *(all)* | **`3.9 s`** | `21.2 s` *(max)* | 43.3% | Live 262-assertion multi-process E2E |

### Edit → Green Convergence (`n = 100` Cycles)

Measuring every sequence from a `Files::edit`/`Files::write` on an agent thread to the first passing Hale gate (`check`, `check --matrix`, `check --units`, `verify`, `test`, or `build`), comparing the early learning era (`c1`–`c17`) against the mature handbook + parallel multi-specialist era (`c18`–`c35`):

| Era | Cycles (`n`) | 1-Shot Green | ≤ 2 Checks | ≤ 3 Checks | Mean Checks | Max Checks | Median Wall Time | p90 Wall Time |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **All (`c1`–`c35`)** | 100 | **75.0%** | **88.0%** | **97.0%** | 1.44 | 8 | 27.0 s | 239.0 s |
| Early (`c1`–`c17`) | 72 | 73.6% | 86.1% | 95.8% | 1.50 | 8 | 28.6 s | 243.3 s |
| **Late (`c18`–`c35`)** | 28 | **78.6%** | **92.9%** | **100.0%** | **1.29** | **3** | 27.0 s | **120.9 s** |

### Signal Quality & Compute Time Budget

- **Where compiler/verifier catches actually came from:** Only **5.8%** of oracle failures were syntax/parse errors; the overwhelming majority were **architectural & verifier findings** (`@sealed`, bus topic completeness, `@bounded_by` / boundedness, placement pools, blocking `birth()`, constitutional claims) and unit-test logic bugs. The oracle spends agent turns enforcing real system invariants in `< 420 ms` rather than nitpicking syntax.
- **Time budget across all 35 sessions (`18.17h` combined LLM + tool wall time):**
  - **96.2%** (`17.48h`): LLM inference (`do.standard` coding round median **`8.24 s`**, p90 `70.0 s`)
  - **3.80%** (`0.69h`): all tool execution combined (`Files::*`, `Git::*`, `Ops::exec`, `Toolchain::*`)
  - **2.56%** (`0.47h`): Hale compiler, verifier, test, build, and doc oracles

At ~`211 ms` `check` / `419 ms` `verify` / `1.43 s` `test`, Hale's oracle latency is already 1–2 orders of magnitude below the inference bottleneck. Reducing wasted rounds (handbook, `hale doc --sigs`, `0 ms` embedded docs, granular parallel specialist stages) moves total wall time far more than further micro-optimizing sub-second checks.

---

## 2. Stack-Up Against `anthropics/rattle`'s Core Goals & Agent Loop

| Dimension | `anthropics/rattle` (`README.md` / `rattle/README.md` / `skills/rattle/SKILL.md`) | Hale + `wand` + [`handbook/`](../handbook/HANDBOOK.md) |
|---|---|---|
| **1. Correctness** | **Deep mathematical functional correctness** down to x86-64 executable bytes via AnTT dependent types (`requires`/`ensures`, verified O3 backend, formal x86+Linux model; frontend→MIR trusted, known holes). | **Architectural, capability, domain & resource-bound verification** ([`policy/law.hl`](../policy/law.hl), `@sealed`, `Credential` taint, `quantity`/`distinct`/`range`, `@bounded_by`, bus/fleet completeness) + fast unit & E2E tests. Does **not** prove algorithmic equivalence or verified machine codegen. |
| **2. Fast compilation & agent feedback loop** | **Targets:** 10× faster debug builds than Rust, `< 100 ms` incremental edit→binary (`--unproved`). **Actual today:** 4–6h bootstrap (12 cores / 32 GiB RAM), ~5 min initial check, *"a small crate takes seconds"* on `.dev`, 45–90 min full tests, and `SKILL.md` advises agents to ***"expect twenty runs or more"*** to close proof obligations. | **Actual today:** `211 ms` `check`, `419 ms` full `verify`, `1.43 s` `test`, `2.44 s` native `build`, **1.29–1.44 checks to green** (`100%` ≤ 3 in late runs), **2.56%** of wall time in oracles. Decidable automatic verification avoids multi-round manual proof-tactic loops. |
| **3. Fast binaries** | Verified self-hosted O3 backend competitive with LLVM O3 (verified `zlib` ~1.5× `libdeflate`, inline AVX-512 proofs; x86-64 Linux no-glibc only). | Native LLVM 18 backend (no GC, no borrow checker) on macOS arm64 + Linux (`hale 0.49` fixed macOS arena RSS `538 → 120 MB`). Targets networked services rather than verified inline asm. |
| **4. Agent onboarding (`skills/` vs. `handbook/`)** | Two Agent Skills (`skills/rattle`, `skills/antt`) + `GUIDE.md` (~5K tok) + `errors.md` + `large.md` + `lemmas.md`; relies on `grep -Rn` over library specs. | Self-verified [`handbook/`](../handbook/HANDBOOK.md) ([`verify_handbook.sh`](../handbook/verify_handbook.sh) checks, tests, formats, and verifies all 6 recipes with 0 findings) + 4 budgeted role hats ([`HAT.md`](../handbook/HAT.md) ≤ 1.6K tok always-on) + live `0–158 ms` `Toolchain::doc` & `hale doc --sigs` + `guard`/`ops` rails & parallel specialist teams. |

---

## 3. Stack-Up Against All 10 of Rattle's Listed Open Questions

From `anthropics/rattle/README.md#open-questions`, **6 of Anthropic's 10 open questions correspond directly to capabilities Hale already designs first-class**, while the other 4 mark areas where Rattle goes deeper or both face open frontiers:

| # | Rattle Open Question | Status in Hale / Depot |
|---:|---|---|
| 1 | **Effects** — unify syscall/panic/termination checks into a surface effect system | **Ahead.** Surface effects + `claims` / `constitution`s (`effects(secret_use)`, `where async_io`, `forbid reaches(...)`, `std::law::Standard`). |
| 2 | **Contract legibility / "pit of success"** — make contracts readable without knowing AnTT | **Ahead.** [`policy/law.hl`](../policy/law.hl), strong units/ranges/`distinct`, `@sealed`, and `///` + `hale doc --sigs` read like plain engineering specs with no proof-assistant syntax. |
| 3 | **Resource bounds & abort-freedom** — rule out stack and heap overflows | **Ahead on heap/collections, partial on stack.** `capacity { pool ... }`, `bounded[T; N]`, `@form(...)`, and `@bounded_by` are verified by `hale verify`; stack overflow is not machine-proved. |
| 4 | **Scaling verification to distributed systems** — Rattle verifies a single Linux process | **Hale's home turf.** `topic`/`bus`, `main locus`, `fleet locus`, `hale check --matrix`, `hale fleet check`, and cross-binary constitutions (`one_object_event_publisher == 1`, `node_never_publishes_events == 0`). |
| 5 | **More targets** — Rattle supports x86-64 Linux (no glibc) only | **Ahead.** LLVM 18 backend running natively on macOS arm64 + Linux today (plus WASM/browser `@export locus`). |
| 6 | **Toolchain & package management** — Bazel monorepo assumption, no package registry | **Ahead.** Single-binary `hale` CLI (`check`, `verify`, `test`, `build`, `fmt`, `doc --sigs`, `fetch`, `api export`, `fleet`, `deploy render`) + `hale.toml` `[deps]` + `hale.lock`. |
| 7 | **Proving liveness & constant time** — termination proved, not liveness or side channels | **Open in both.** Hale enforces static `@secret` / `reveal_text()` taint flow, not constant-time timing or liveness proofs. |
| 8 | **Proving FFI** — C calls take their contract as an axiom | **Same gap in both.** Hale's `@ffi("c")` trusts C boundaries too, though `claims` + `hale.toml [ffi]` isolate where FFI may be reached. |
| 9 | **Kernel development** — freestanding target, hardware model, custom asm stubs | **Rattle's turf.** Rattle targets bare-metal/OS kernels & verified inline asm; Hale targets networked services, fleets, and organisms. |
| 10 | **Incremental adoption** — adopting inside existing Rust / JS / JVM / .NET ecosystems | **Rattle has a Rust dialect on-ramp** (`#![dialect(Rust)]`); Hale is greenfield + C FFI. |

---

## 4. Complementary Layers & Ideas Worth Borrowing

Rattle and Hale sit on **opposite, complementary sides of the verification spectrum**:

- **Rattle** pushes verification *downward* inside a single process — through dependent-type functional specs and a verified O3 compiler down to x86-64 bytes — trading fast, automatic agent iteration for deep algorithmic proofs.
- **Hale + `wand` + Handbook** pushes verification *upward and outward* — legible domain types, capability/effect constitutions, bounded arenas, secret taint, and multi-binary fleet topology — keeping the full verification oracle automatic, sub-second, and at **~1.3 tries to green**.

Two concrete habits from `anthropics/rattle`'s agent skills are directly worth adopting in the Hale Handbook:
1. **Negative-test the law (`skills/rattle/references/large.md` #12):** *"Break the body on purpose and check that the build refuses it"* — verify that a newly authored `constitution` claim or `smoke_e2e.sh` gate actually fails on a deliberate violation rather than passing vacuously.
2. **Symptom-indexed diagnostic table (`skills/rattle/references/errors.md`):** A compact **`Seen → Cause → Write`** lookup table keyed on exact compiler/verifier message substrings so agents resolve unfamiliar errors in one lookup instead of guessing.

---

## 5. Methodology Notes

- Metrics are parsed directly from `depot/.wand/conversations/c1.jsonl` through `c35.jsonl` (gitignored local session logs).
- `wand` returns `status: "ok"` on `Toolchain::*` and `Ops::exec` tool calls even when the underlying compiler exits non-zero; pass/fail counts above parse the inner JSON `code` field (with regex fallback for log lines whose `detail` payload exceeded `wand`'s truncation limit) and detect failure markers (`FAIL `, `failed`, `finding`, `parse error:`, `type error:`) even when shell pipes such as `2>&1 | tail` masked exit codes.
- Single-command latency rows exclude compound `&&`/`;`/`|` shell chains so each oracle's wall time reflects that tool alone.
