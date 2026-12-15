# `depot` — Unified Object Storage Gateway for the Hale Ecosystem

> **One canonical systems API over Local Drives (`Local`), Mounted Shares (`Mount`), and Object Stores (`Object`) — built in Hale's `%DESIGN v1` layered locus tower with compiler-proven architectural laws.**

`depot` serves two intentional purposes at once:

1. **The architectural seed & future direction for object storage in the Hale ecosystem** — unifying heterogeneous local, mounted-share, and cloud object storage behind a single typed, quota-enforced, policy-routed systems API and multi-binary replication fleet (the same way a unified model gateway wraps heterogeneous LLM backends behind one clean contract).
2. **A long-term training, evaluation, and stress-testing ground for Hale coding models, prompts, and agent harnesses** — a real 7-seed, 2-binary, 3,008-LOC Hale workspace with compiler-verified `claims`, `hale verify` (`0 findings`), `hale fleet check`, and a 79-assertion live E2E suite designed to benchmark models, harvest language/handbook friction, and stress-test multi-agent workflows.

---

## 1. Why `depot` Exists (Ecosystem Direction)

In local-first and hybrid clusters (workstations, home/lab mounted shares, and cloud object buckets), applications shouldn't care whether bytes live on NVMe, an NFS/SMB share, or a cloud object store — nor should a silently unmounted share ever trick a service into filling the host's root disk.

`depot` establishes the Hale-native pattern for infrastructure storage services:

- **One typed surface, three storage tiers:** `Local` (hot local disk), `Mount` (warm mounted share with mandatory mount-sentinel liveness checks and same-mount atomic staging to prevent `EXDEV` and root-disk leaks), and `Object` (cold/remote object store with native AWS SigV4 signing and `std::secret::Credential` taint isolation).
- **Architecture enforced by one shared constitution, not Markdown prose:** Every isolation and confinement boundary lives in a single Layer-0 policy seed ([`policy/law.hl`](./policy/law.hl), rendered via `hale doc ./policy`) and is enforced across every binary entrypoint by [`hale.toml`](./hale.toml) + **`hale check --matrix .`**, alongside `hale verify` (`0 findings`) and `hale fleet check`.
- **Compile-time units & bounded domain types:** Byte quotas, sizes, deltas, counters, and mirror priorities use Hale's compile-time `ByteCount` (`quantity Int in B`, `100MiB`, `0KiB`), `ItemCount`, `PriorityLevel` (`1..=10`), and native `Duration` — audited in CI with `hale check --units ./proto`.
- **Lateral decoupling across binaries:** The HTTP gateway (`gateway/`) publishes `proto::ObjectChanged` events over a `unix` bus socket to independent `replicator/` worker binaries (`gw-0 -> rep-0, rep-1`) that share only pure Layer-0 `proto/` and `policy/` seeds — zero shared database locks or direct coupling.

---

## 2. Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto)  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                      `PriorityLevel`), `@wire_case` enums, `x?: T` PATCH, SHA-256,
                                      `topic ObjectChanged` (ZERO publishing loci)
                        policy/       Shared architectural constitutions (`DepotBase extends std::law::Standard`
                                      -> `DepotGatewayLaw`, `DepotReplicatorLaw`) + shared `net_g`

Layer 1 (domain Σ)      catalog/      @sealed BucketCatalog (@form(hashmap) buckets & objects,
                                      @form(vec) journal, `ByteCount` conservation closure, atomic save)
                        backends/     @sealed LocalBackend, @sealed MountBackend (sentinel + .staging/),
                                      @sealed ObjectBackend (AWS SigV4 + `std::secret::Credential` + `std::hex::encode`)
                        router/       @sealed StorageRouter (@form(lru_cache) meta + idempotency caches,
                                      policy routing, quota gate, on_failure restart, api DepotApi)

Layer 2 (binaries ⊥)    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest +
                                      fallback:, unix bus publisher, split work/edge placement pools)
                        replicator/   main locus ReplicatorWorker (`adopt DepotReplicatorLaw`, `@form(heap)`
                                      `Duration`-ordered queue, `@form(ring_buffer)` audit trail, unix subscriber)

Layer 3 (Multi-Σ)       fleet/        fleet locus DepotFleet (1× gateway + 2× replicator over unix route,
                                      verified end-to-end by `hale fleet check ./fleet`)
```

### Seed Inventory

| Seed | Layer | Key Hale Constructs | Gate |
|---|---|---|---|
| `proto/` | 0 (`Σ-proto`) | `ByteCount` (`quantity Int in B`), `ItemCount`, `PriorityLevel`, `@wire_case(snake)`, `x?: T`, `topic`, SHA-256 | `hale check --units` · `hale test` |
| `policy/` | 0 (`Law`) | `DepotBase extends std::law::Standard`, `DepotGatewayLaw`, `DepotReplicatorLaw`, shared `net_g` | `hale doc ./policy` · `hale check --matrix .` |
| `catalog/` | 1 (`Σ`) | `@sealed`, `@form(hashmap)`, `@form(vec)`, `ByteCount` `closure`, atomic JSON save | `hale check` · `hale test` |
| `backends/` | 1 (`Σ`) | `@sealed`, mount sentinel, `.staging/` rename, AWS SigV4 (`reveal_text()` + `std::hex::encode`) | `hale check` · `hale test` |
| `router/` | 1 (`Σ`) | `@sealed`, `@form(lru_cache)`, `on_failure`, `bus publish`, `api DepotApi` | `hale check` · `hale test` |
| `gateway/` | 2 (`Σ.root`) | `main locus`, `adopt DepotGatewayLaw`, `http::Rest` + `fallback:`, split `placement` pools | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `replicator/` | 2 (`Σ.root`) | `main locus`, `adopt DepotReplicatorLaw`, `may_be_empty`, `@form(heap)` (`Duration`), `@form(ring_buffer)` | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `fleet/` | 3 (`Multi-Σ`) | `fleet locus`, `replicas(1)` + `replicas(2)`, `unix` binding, cross-binary fleet `claims` | `hale fleet check ./fleet` |

### Compiler-Proven Shared Constitution (`policy/law.hl`)

Architectural laws are defined **once** in [`policy/law.hl`](./policy/law.hl) and bound to every binary entrypoint in [`hale.toml`](./hale.toml) (`[environments.depot]` enforces `DepotBase`, which extends `std::law::Standard`). Neither `gateway/main.hl` nor `replicator/main.hl` duplicates inline claims; inspect the rendered constitution straight from source with:

```sh
hale doc ./policy
hale check --matrix .
```

---

## 3. Quickstart: Verify, Build & Run

### Run Every Compiler Gate & Unit Test Suite

```sh
# 1. Verify the shared constitution matrix across every entrypoint + audit compile-time units
hale check --matrix .
hale check --units ./proto

# 2. Typecheck & unit-test all Layer 0/1 seeds (silent stdout on pass)
hale test ./proto
hale test ./catalog
hale test ./backends
hale test ./router

# 3. Strict architecture & law verification (MUST report 0 findings)
hale verify ./gateway
hale verify ./replicator

# 4. Build native binaries
hale build ./gateway
hale build ./replicator

# 5. Verify multi-binary fleet topology & cross-binary claims (gw-0 -> rep-0, rep-1)
hale fleet check ./fleet

# 6. Verify the Hale Agent Handbook (v3.1) recipes, units, matrix & hat token budgets
sh handbook/verify_handbook.sh
```

### Run the Live 2-Binary Fleet Locally

For Hale `unix` bus bindings, the subscriber creates the socket — always start `replicator` before `gateway`:

```sh
# Prepare local storage root and a simulated mount share with sentinel
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

# Remove any stale socket, start replicator first, wait for socket
rm -f /tmp/depot-events.sock
./replicator/replicator &
REP_PID=$!
until [ -S /tmp/depot-events.sock ]; do sleep 0.1; done

# Start gateway (serves HTTP API + status index on 127.0.0.1:8095)
DEPOT_LOCAL_ROOT=/tmp/depot-local \
DEPOT_MOUNT_DIR=/tmp/depot-mount \
./gateway/gateway &
GW_PID=$!
```

### Run the Live End-to-End Smoke Suite (79 Assertions)

```sh
sh smoke_e2e.sh
```

`smoke_e2e.sh` exercises `/healthz`, `/`, `/api/stats`, bucket CRUD & `PATCH` partial updates, object PUT/GET/DELETE across `Local` and `Mount`, SHA-256 verification, quota enforcement + overwrite delta math, idempotency keys, live mount-sentinel removal (`BackendDown`) & recovery, path-traversal rejection, and live `gateway` → `replicator` `unix` bus delivery.

### HTTP API Surface (`127.0.0.1:8095`)

| Method & Path | Handler | Notes |
|---|---|---|
| `GET /healthz` | `DepotFallback` | `200` `{"ok":true,"service":"depot"}` |
| `GET /` | `DepotFallback` | Compact HTML status & API index |
| `GET /api/stats` | `StorageRouter` | Catalog counts + `local_ok`, `mount_ok`, `object_configured` |
| `GET /api/buckets` | `StorageRouter` | List all configured buckets |
| `POST /api/buckets` | `StorageRouter` | Create bucket (`201`; `backend`: `local \| mount \| object`, `storage_class`: `hot \| warm \| cold`) |
| `GET /api/buckets/{name}` | `StorageRouter` | Fetch bucket config & usage |
| `PATCH /api/buckets/{name}` | `StorageRouter` | Partial update (`storage_class?`, `backend?`, `max_bytes?`) |
| `DELETE /api/buckets/{name}` | `StorageRouter` | Delete empty bucket (`204`; `409` if non-empty) |
| `GET /api/buckets/{name}/objects` | `StorageRouter` | List object metadata in bucket |
| `POST /api/objects` | `StorageRouter` | Put object (`201`; optional `idempotency_key`) |
| `GET /api/objects/{bucket}/{key}` | `StorageRouter` | Read object metadata + payload (verifies SHA-256) |
| `DELETE /api/objects/{bucket}/{key}` | `StorageRouter` | Delete object (`204`) |

---

## 4. Roadmap: Toward Production Hale Object Storage

`depot` currently ships a complete, verified vertical slice of the control plane, drivers, router, laws, and replication event bus. Next milestones toward a daily-driver storage service for the Hale ecosystem:

1. **Streaming Binary & Object-Store Wire Plane:** Raw binary `PUT`/`GET`/`HEAD` routes, streaming chunked/multipart uploads, `Range` reads, and optional S3-compatible auth so existing S3 CLI/SDK clients can talk directly to `depot`.
2. **Active Tiering & Background Scrubbing in `replicator/`:** Turn the `ReplicationQueue` (`@form(heap)`) into an active background worker that mirrors `Hot` objects across tiers (`Local` → `Mount` → `Object`), executes lifecycle transitions (`Hot` → `Warm` → `Cold`), and runs periodic SHA-256 bit-rot verification.
3. **Resilient Failover & Read-Through Caching:** Configurable primary + mirror backends per bucket so reads survive an offline mount share or cold-tier latency via local cache promotion.
4. **Live Web Console on `fallback:`:** Replace the minimal HTML index in `gateway/main.hl` with an interactive browser console showing bucket utilization, live `Local`/`Mount`/`Object` mount health, object browser, and recent replication activity.

---

## 5. `depot` as an Agentic Training & Evaluation Ground

Because Hale is out-of-distribution for frontier and local models alike, simple CRUD toy benchmarks saturate too early. `depot` was specifically engineered as a **multi-seed, multi-binary, compiler-verified evaluation ground** that stresses every hard dimension of autonomous software engineering at once:

- **Architectural decomposition & seam discipline** across 7 seeds (`SPEC.md` → `SEAMS.md` → 3 parallel workers → integration → E2E QA).
- **Compile-time law proving** (`hale verify` `0 findings`, `adopt`, `forbid reaches ... avoiding`, `effects(secret_use)`, `placement` sync/async I/O separation, `hale fleet check`).
- **Real systems engineering edge cases** (atomic same-mount staging, mount-sentinel liveness, AWS SigV4 byte/HMAC crypto under secret taint analysis, `unix` socket boot ordering).

### Reference Baseline Run (`depot-team@2` on `wand` + `voice`, 2+1 DGX Spark)

Built live using **2× DeepSeek v4.1 Flash** (`do.standard`) + **1× Qwen 4** (`think.deep`) with the `~1.5K`-token Tier-0 Hale hat + on-demand `Toolchain::doc`:

| Stage | Role | Model | Wall Time | Rounds | Compile Errs | `verify` | Deliverable |
|---|---|---|---:|---:|---:|---:|---|
| 1 | `Architect` | Qwen 4 | 27m08s | 103 | 10 | 2 (`0 findings`) | `proto/` (`322` LOC) + `SEAMS.md` (**0 seam mismatches**) |
| 2 (∥) | `CatalogDev` | DeepSeek | 12m14s | 42 | 3 | 1 (`0 findings`) | `catalog/` (`689` LOC) |
| 2 (∥) | `BackendsDev` | DeepSeek | 65m57s | 200 | 30 | 3 (`0 findings`) | `backends/` (`1,113` LOC; diagnosed & worked around `hale #2422`) |
| 2 (∥) | `ReplicatorDev` | Qwen 4 | **2m35s** | **26** | **0** | 1 (`0 findings`) | `replicator/` (`88` LOC — 1-shotted) |
| 3 | `Integrator` | DeepSeek | 10m11s | 55 | 4 | 5 (`0 findings`) | `router/` + `gateway/` + `fleet/` (`796` LOC, 2 `doc` calls) |
| 4 | `QA` | DeepSeek | 13m07s | 61 | **0** | 6 (`0 findings`) | `smoke_e2e.sh` (**79/79** green) + `HANDBOOK_GAPS.md` |

### Closed-Loop Value Already Harvested

Running agents on `depot` directly drove measurable improvements up the entire stack:

- **Hale Agent Handbook v3.0:** Every compiler surprise and operational pitfall captured in [`HANDBOOK_GAPS.md`](./HANDBOOK_GAPS.md) (secret taint sinks, `http::Rest` `422` wire format, `std::regex` pattern-first/no-anchors, `or { ... };` cascades, `std::process::run` newline-delimited argv, `unix` bus boot order, configured `main locus` partial construction) was distilled back into the `~1.5K`-token `hale` hat and 8 on-demand topics shipped in `wand`.
- **Hale Compiler (`hale #2422` / PR #2423):** `BackendsDev` implementing AWS SigV4 inside `std::secret::Credential::reveal_text()` uncovered stale `std::encoding::*` paths in the compiler's reveal allowlist — fixed upstream on Hale `main` the same day.
- **`wand` Harness:** Validated `Toolchain::verify`, flat memory under `parallel: 3` streaming, and `Work::done` reliability across 487 rounds and 2+ hours of continuous multi-agent execution.

### Using `depot` to Benchmark New Models, Hats, or Harnesses

`depot` supports three repeatable benchmark tiers against the same objective oracle (`hale test` + `hale verify` `0 findings` + `hale fleet check` + `smoke_e2e.sh`):

1. **Single-seed slice (10–25 min):** Keep `proto/` and `SEAMS.md` fixed; wipe `catalog/` (stateful `@form` + `closure` + persistence) or `backends/` (FS + Mount + SigV4 crypto + secrets) and benchmark a single model/prompt.
2. **Integration & law-proving slice (10–15 min):** Keep Layers 0–1 fixed; wipe `router/`, `gateway/`, and `fleet/` and measure how cleanly a model composes `main locus`, 6 `claims`, `placement`, and `fleet locus`.
3. **Full clean-room team run (4 stages):** Start from [`SPEC.md`](./SPEC.md) alone in a fresh worktree and score wall time, total rounds, compile errors, `Toolchain::doc` lookups, seam defects, `hale verify` findings, and `smoke_e2e.sh` pass rate.

---

## Key Files

- [`policy/law.hl`](./policy/law.hl) — Shared compiler-enforced constitutional law (`DepotBase extends std::law::Standard` → `DepotGatewayLaw`, `DepotReplicatorLaw`; rendered with `hale doc ./policy`)
- [`handbook/`](./handbook/HANDBOOK.md) — Hale Agent Handbook v3.1 (Hale 0.45.0) + self-verifying CI gate (`sh handbook/verify_handbook.sh`)
- [`bench/results/OVERNIGHT_REPORT_20261215.md`](./bench/results/OVERNIGHT_REPORT_20261215.md) — Controlled 4-way model & handbook benchmark report (`depot-bench-v1`)
- [`SPEC.md`](./SPEC.md) & [`SEAMS.md`](./SEAMS.md) — Architectural specification & cross-seed contracts
- [`smoke_e2e.sh`](./smoke_e2e.sh) — 79-assertion live HTTP + Mount + `unix` bus E2E verification script
- [`HANDBOOK_GAPS.md`](./HANDBOOK_GAPS.md) — Empirical friction log harvested from the reference build into Handbook v3.0/v3.1
