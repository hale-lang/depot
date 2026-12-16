# `depot` — Object Storage for the Hale Ecosystem

> **A control-plane gateway and per-host storage nodes, joined by one-time HMAC-signed presigned transfer URLs — built in Hale's `%DESIGN v1` layered locus tower with compiler-proven architectural laws.**

`depot` serves two intentional purposes at once:

1. **The architectural seed & future direction for object storage in the Hale ecosystem** — unifying heterogeneous
   local, mounted-share, and cloud object storage behind a single typed, quota-enforced, policy-routed control
   plane and independent storage-node binaries (the same way a unified model gateway wraps heterogeneous LLM
   backends behind one clean contract).
2. **A long-term training, evaluation, and stress-testing ground for Hale coding models, prompts, and agent
   harnesses** — a real 9-seed, 2-binary Hale workspace with compiler-verified `claims`, `hale verify`
   (`0 findings`), `hale fleet check`, and a 145-assertion live E2E suite designed to benchmark models, harvest
   language/handbook friction, and stress-test multi-agent workflows.

---

## 1. Why `depot` Exists (Ecosystem Direction)

In local-first and hybrid clusters (workstations, home/lab mounted shares, and cloud object buckets), applications
shouldn't care whether bytes live on NVMe, an NFS/SMB share, or a cloud object store — nor should a silently
unmounted share ever trick a service into filling the host's root disk.

`depot` establishes the Hale-native pattern for infrastructure storage services:

- **Control plane and storage capacity are separate binaries.** The **gateway** (`gateway/`) owns bucket/object
  metadata, quotas and ticket signing; the **storage node** (`node/`) owns the storage drivers and the blob bytes.
  The gateway never touches a blob and never dials HTTP outbound (`gateway_domain_never_dials_http`): clients
  upload and download **directly** against the node through one-time presigned URLs the gateway mints.
- **One typed surface, three storage tiers:** `Local` (hot local disk), `Mount` (warm mounted share with mandatory
  mount-sentinel liveness checks and same-mount atomic staging to prevent `EXDEV` and root-disk leaks), and
  `Object` (cold/remote object store with native AWS SigV4 signing and `std::secret::Credential` taint isolation).
- **Architecture enforced by one shared constitution, not Markdown prose:** every isolation and confinement
  boundary lives in a single Layer-0 policy seed ([`policy/law.hl`](./policy/law.hl), rendered via
  `hale doc ./policy`) and is enforced across every binary entrypoint by [`hale.toml`](./hale.toml) +
  **`hale check --matrix .`**, alongside `hale verify` (`0 findings`) and `hale fleet check`.
- **Compile-time units & bounded domain types:** byte quotas, sizes, deltas, counters, and mirror priorities use
  Hale's compile-time `ByteCount` (`quantity Int in B`, `100MiB`, `0KiB`), `ItemCount`, `PriorityLevel`
  (`1..=10`), and native `Duration` — audited in CI with `hale check --units ./proto`.
- **Lateral decoupling across binaries:** the gateway publishes `proto::ObjectChanged` events over a `unix` bus
  socket to independent storage-node binaries (`gw-0 -> nd-0, nd-1`) that share only pure Layer-0 `proto/` and
  `policy/` seeds — zero shared database locks or direct coupling. The node subscribes to purge blobs and queue
  replication work; the former `replicator/` seed is gone, its duties folded into `nodestore/`.

---

## 2. Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto)  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                      `PriorityLevel`), `@wire_case` enums, `x?: T`, presigned ticket wire
                                      records (`UploadTicketReq/Resp`, `CommitNotice`, `DownloadTicketResp`,
                                      `NodeStats`), SHA-256, canonical signing payloads, `topic ObjectChanged`
                        policy/       Shared architectural constitutions (`DepotBase extends std::law::Standard`
                                      -> `DepotGatewayLaw`, `DepotNodeLaw`) + shared `net_g`

Layer 1 (domain Σ)      tickets/      @sealed TicketSigner (HMAC-SHA256 via `std::secret::Signer`),
                                      @sealed TicketGate (signer + single-use UsedTickets LRU), RFC 3986
                                      upload/download URL builders, commit receipts
                        catalog/      @sealed BucketCatalog (@form(hashmap) buckets & objects, @form(vec)
                                      journal, `ByteCount` conservation closure, atomic save)
                        backends/     @sealed LocalBackend, @sealed MountBackend (sentinel + .staging/),
                                      @sealed ObjectBackend (AWS SigV4 + `std::secret::Credential`);
                                      string AND binary (`put_bytes`/`get_bytes`) I/O
                        router/       @sealed StorageRouter (@form(lru_cache) meta + idempotency caches,
                                      quota gate before mint, on_failure restart, bus publisher, api DepotApi)
                        nodestore/    @sealed NodeEngine (three drivers, TicketGate, AuditRing ring buffer,
                                      ReplicationQueue heap, ObjectChanged subscriber) + @sealed NodeHttp
                                      (`std::http::Handler`: /healthz, /node/stats, /u/:ticket_id, /d/:ticket_id)

Layer 2 (binaries ⊥)    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest + fallback:,
                                      unix bus publisher, 127.0.0.1:8095, ZERO backends import)
                        node/         main locus StorageNode (`adopt DepotNodeLaw`, std::http::Server with
                                      NodeHttp on 127.0.0.1:8096, unix bus subscriber — the node starts FIRST)

Layer 3 (Multi-Σ)       fleet/        fleet locus DepotFleet (1× gateway + 2× node over unix route,
                                      verified end-to-end by `hale fleet check ./fleet`)
```

### Seed Inventory

| Seed | Layer | Key Hale Constructs | Gate |
|---|---|---|---|
| `proto/` | 0 (`Σ-proto`) | `ByteCount` (`quantity Int in B`), `ItemCount`, `PriorityLevel`, `@wire_case(snake)`, `x?: T`, ticket wire records, `topic`, SHA-256 + canonical payloads | `hale check --units` · `hale test` |
| `policy/` | 0 (`Law`) | `DepotBase extends std::law::Standard`, `DepotGatewayLaw`, `DepotNodeLaw`, shared `net_g` | `hale doc ./policy` · `hale check --matrix .` |
| `tickets/` | 1 (`Σ`) | `@sealed`, `std::secret::Signer`, `@form(lru_cache)` single-use tickets, RFC 3986 URL builders | `hale check` · `hale test` |
| `catalog/` | 1 (`Σ`) | `@sealed`, `@form(hashmap)`, `@form(vec)`, `ByteCount` `closure`, atomic JSON save | `hale check` · `hale test` |
| `backends/` | 1 (`Σ`) | `@sealed`, mount sentinel, `.staging/` rename, binary `put_bytes`/`get_bytes`, AWS SigV4 (`reveal_text()` + `std::hex::encode`) | `hale check` · `hale test` |
| `router/` | 1 (`Σ`) | `@sealed`, `@form(lru_cache)`, `on_failure`, `bus publish`, `api DepotApi` (no drivers) | `hale check` · `hale test` |
| `nodestore/` | 1 (`Σ`) | `@sealed`, `@form(ring_buffer)`, `@form(heap)` (`Duration`), `bus subscribe`, `std::http::Handler` (`body_bytes`, raw response) | `hale check` · `hale test` |
| `gateway/` | 2 (`Σ.root`) | `main locus`, `adopt DepotGatewayLaw`, `http::Rest` + `fallback:`, split `placement` pools | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `node/` | 2 (`Σ.root`) | `main locus`, `adopt DepotNodeLaw`, `std::http::Server`, bus subscriber (creates socket) | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `fleet/` | 3 (`Multi-Σ`) | `fleet locus`, `replicas(1)` + `replicas(2)`, `unix` binding, cross-binary fleet `claims` | `hale fleet check ./fleet` |

### Compiler-Proven Shared Constitution (`policy/law.hl`)

Architectural laws are defined **once** in [`policy/law.hl`](./policy/law.hl) and bound to every binary entrypoint
in [`hale.toml`](./hale.toml) (`[environments.depot]` enforces `DepotBase`, which extends `std::law::Standard`).
Neither `gateway/main.hl` nor `node/main.hl` duplicates inline claims; inspect the rendered constitution straight
from source with:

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
hale test ./tickets
hale test ./catalog
hale test ./backends
hale test ./router
hale test ./nodestore

# 3. Strict architecture & law verification (MUST report 0 findings)
hale verify ./gateway
hale verify ./node

# 4. Build native binaries
hale build ./gateway
hale build ./node

# 5. Verify multi-binary fleet topology & cross-binary claims (gw-0 -> nd-0, nd-1)
hale fleet check ./fleet

# 6. Verify the Hale Agent Handbook (v3.2) recipes, units, matrix & hat token budgets
sh handbook/verify_handbook.sh
```

### Run the Live 2-Binary Fleet Locally (node first!)

For Hale `unix` bus bindings, the **subscriber** creates the socket — the storage node subscribes to
`proto::ObjectChanged`, so always start `node` before `gateway`:

```sh
# Prepare local storage root and a simulated mount share with sentinel
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

# Remove any stale socket, start the storage node first, wait for the socket
rm -f /tmp/depot-events.sock
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_LOCAL_ROOT=/tmp/depot-local \
DEPOT_MOUNT_DIR=/tmp/depot-mount \
DEPOT_GATEWAY_URL=http://127.0.0.1:8095 \
DEPOT_NODE_ID=node-1 \
./node/node &
until [ -S /tmp/depot-events.sock ]; do sleep 0.1; done

# Start the control-plane gateway (HTTP API + status index on 127.0.0.1:8095)
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_CATALOG_FILE=/tmp/depot-catalog.json \
DEPOT_NODE_URL=http://127.0.0.1:8096 \
DEPOT_NODE_ID=node-1 \
./gateway/gateway &
```

Both binaries read `DEPOT_TICKET_SECRET` through `std::secret::Signer` — the same key signs and verifies the
one-time transfer tickets and the node's commit receipts.

### Run the Live End-to-End Smoke Suite (145 Assertions)

```sh
sh smoke_e2e.sh
```

`smoke_e2e.sh` boots the node then the gateway and exercises: health & stats on `:8095` and `:8096`, bucket CRUD,
`POST /api/uploads` -> direct raw `PUT` to the node's `upload_url` -> catalog lists the object, upload replay
(`410`), tampered sig/params (`403`), wrong size/sha256 (`400`), pre-upload quota rejection (`422`), duplicate
`idempotency_key` (`409`), `GET /api/objects/{bucket}/{key}` -> direct `GET` on `download_url` -> exact bytes +
`ETag`, download replay (`410`), Mount round-trip then removing `.depot-mounted` -> `503 BackendDown` without
corrupting the catalog, `DELETE` (`204`) -> async blob removal on `$LOCAL_ROOT` with `/node/stats`
`delete_events >= 1`, and a gateway restart reloading the catalog and minting fresh working download URLs.

### HTTP API Surface

**Control-plane gateway (`127.0.0.1:8095`)** — metadata, quotas, ticket minting; never touches blobs:

| Method & Path | Handler | Notes |
|---|---|---|
| `GET /healthz` | `DepotFallback` | `200` `{"ok":true,"service":"depot"}` |
| `GET /` | `DepotFallback` | Compact HTML status & API index |
| `GET /api/stats` | `StorageRouter` | Catalog counts + `default_node_id`, `default_node_url`, `tickets_minted`, `commits_recorded` |
| `GET /api/buckets` | `StorageRouter` | List all configured buckets |
| `POST /api/buckets` | `StorageRouter` | Create bucket (`201`; `backend`: `local \| mount \| object`, `storage_class`: `hot \| warm \| cold`) |
| `GET /api/buckets/{name}` | `StorageRouter` | Fetch bucket config & usage |
| `PATCH /api/buckets/{name}` | `StorageRouter` | Partial update (`storage_class?`, `backend?`, `max_bytes?`) |
| `DELETE /api/buckets/{name}` | `StorageRouter` | Delete empty bucket (`204`; `409` if non-empty) |
| `GET /api/buckets/{name}/objects` | `StorageRouter` | List object metadata in bucket |
| `POST /api/uploads` | `StorageRouter` | Mint a one-time presigned upload URL (`201`; quota gate before mint, `409` duplicate idempotency key) |
| `POST /api/commits` | `StorageRouter` | Record a node's signed commit receipt (`200` -> `ObjectMeta`) |
| `GET /api/objects/{bucket}/{key}` | `StorageRouter` | Mint a one-time presigned download URL (`200` -> `DownloadTicketResp`) |
| `DELETE /api/objects/{bucket}/{key}` | `StorageRouter` | Delete object metadata (`204`; node purges the blob asynchronously) |

**Storage node (`127.0.0.1:8096`)** — owns the drivers and the blob bytes:

| Method & Path | Notes |
|---|---|
| `GET /healthz` | `200` `{"ok":true,"service":"depot-node","node_id":"..."}` |
| `GET /node/stats` | `200` JSON `NodeStats` (driver health, event counters, `used_tickets`, upload/download counts) |
| `PUT /u/:ticket_id` | Redeem a one-time upload ticket (`403` bad sig, `410` expired/spent, `400` size/sha256 mismatch, `503` backend down, `200` committed `ObjectMeta`) |
| `GET /d/:ticket_id` | Redeem a one-time download ticket (`403` bad sig, `410` expired/spent, `404` missing, `503` backend down, `500` sha mismatch, `200` raw bytes + `ETag: "<sha256>"`) |

### Binary Backend API (`backends/`)

Every driver exposes both a string API and a **binary-safe** pair for the node's transfer routes:

| Driver | String | Binary (`Bytes`) |
|---|---|---|
| `LocalBackend` | `put(bucket, key, data) -> sha256`, `get(bucket, key) -> String` | `put_bytes(bucket, key, data) -> sha256`, `get_bytes(bucket, key) -> Bytes` |
| `MountBackend` | `put`, `get` | `put_bytes`, `get_bytes` (same `.staging/` + `rename` discipline) |
| `ObjectBackend` | `put`, `get` | `put_bytes`, `get_bytes` (SigV4 over raw bytes) |

All three also keep `head_size(bucket, key) -> ByteCount`, `remove(bucket, key)`, and `kind()`.

---

## 4. Roadmap: Toward Production Hale Object Storage

`depot` currently ships a complete, verified vertical slice of the control plane, storage node, drivers, laws, and
replication event bus. Next milestones toward a daily-driver storage service for the Hale ecosystem:

1. **Streaming & Range reads:** chunked/multipart uploads, `Range` reads, and optional S3-compatible auth so
   existing S3 CLI/SDK clients can talk directly to a storage node.
2. **Active tiering in `nodestore/`:** turn the `ReplicationQueue` (`@form(heap)`) into an active background
   worker that mirrors `Hot` objects across tiers (`Local` -> `Mount` -> `Object`), executes lifecycle
   transitions (`Hot` -> `Warm` -> `Cold`), and runs periodic SHA-256 bit-rot verification.
3. **Resilient failover & read-through caching:** multiple storage nodes per bucket so reads survive an offline
   mount share or cold-tier latency via local cache promotion.
4. **Live Web Console on `fallback:`:** replace the minimal HTML index in `gateway/main.hl` with an interactive
   browser console showing bucket utilization, live node health, object browser, and recent replication activity.

---

## 5. `depot` as an Agentic Training & Evaluation Ground

Because Hale is out-of-distribution for frontier and local models alike, simple CRUD toy benchmarks saturate too
early. `depot` was specifically engineered as a **multi-seed, multi-binary, compiler-verified evaluation ground**
that stresses every hard dimension of autonomous software engineering at once:

- **Architectural decomposition & seam discipline** across 9 seeds (`SPEC.md` -> `SEAMS.md` -> parallel workers
  -> integration -> E2E QA).
- **Compile-time law proving** (`hale verify` `0 findings`, `adopt`, `forbid reaches ... avoiding`,
  `effects(secret_use)`, `placement` sync/async I/O separation, `hale fleet check`).
- **Real systems engineering edge cases** (atomic same-mount staging, mount-sentinel liveness, AWS SigV4
  byte/HMAC crypto under secret taint analysis, one-time HMAC ticket replay protection, `unix` socket boot
  ordering, bus-delivery scheduling on a cooperative pool).

### Using `depot` to Benchmark New Models, Hats, or Harnesses

`depot` supports three repeatable benchmark tiers against the same objective oracle (`hale test` + `hale verify`
`0 findings` + `hale fleet check` + `smoke_e2e.sh`):

1. **Single-seed slice (10–25 min):** Keep `proto/` and `SEAMS.md` fixed; wipe `catalog/` (stateful `@form` +
   `closure` + persistence) or `backends/` (FS + Mount + SigV4 crypto + secrets) and benchmark a single model/prompt.
2. **Integration & law-proving slice (10–15 min):** Keep Layers 0–1 fixed; wipe `router/`, `nodestore/`,
   `gateway/`, `node/`, and `fleet/` and measure how cleanly a model composes `main locus`, `claims`, `placement`,
   and `fleet locus`.
3. **Full clean-room team run (4 stages):** Start from [`SPEC.md`](./SPEC.md) alone in a fresh worktree and score
   wall time, total rounds, compile errors, `Toolchain::doc` lookups, seam defects, `hale verify` findings, and
   `smoke_e2e.sh` pass rate.
