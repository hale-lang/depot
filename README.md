# `depot` — Object Storage for the Hale Ecosystem

> **Depot v2.1 — a control-plane gateway and per-host storage nodes, joined by one-time HMAC-signed presigned transfer URLs and a NATS placement auction, built in Hale's `%DESIGN v1` layered locus tower with compiler-proven architectural laws.**

`depot` serves two intentional purposes at once:

1. **The architectural seed & future direction for object storage in the Hale ecosystem** — unifying heterogeneous
   local, mounted-share, and cloud object storage behind a single typed, quota-enforced, policy-routed control
   plane and independent storage-node binaries (the same way a unified model gateway wraps heterogeneous LLM
   backends behind one clean contract).
2. **A long-term training, evaluation, and stress-testing ground for Hale coding models, prompts, and agent
   harnesses** — a real 11-seed, 2-binary Hale workspace with compiler-verified `claims`, `hale verify`
   (`0 findings`), `hale fleet check`, and a 191-assertion live 2-node NATS E2E suite designed to benchmark
   models, harvest language/handbook friction, and stress-test multi-agent workflows.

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
- **Lateral decoupling across binaries over NATS:** the gateway and independent storage-node binaries
  (`gw-0 -> nd-0, nd-1`) share only pure Layer-0 `proto/` and `policy/` seeds — zero shared database locks or
  direct coupling — and talk over the vendored `hale-lang/pond` `realtime/nats` transport
  (`nats::NatsConn` + `nats::NatsAdapter` bindings). With no `unix` socket, **gateway and nodes boot in any
  order** and nodes join or leave at will. The node subscribes to purge blobs and queue replication work; the
  former `replicator/` seed is gone, its duties folded into `nodestore/`.
- **Placement auctions, not static routing (v2.1):** `POST /api/uploads` scatters a `proto::PlacementBidReq`
  over NATS (`depot.placement.bid`) to every live node and gathers `proto::PlacementBid` replies on a fresh
  reply inbox for a short window; the pure scorer `proto::choose_winning_bid` picks the most available
  headroom (ties: fewest in-flight transfers, then lexicographic `node_id`). Each bidding node takes a
  short-lived hold in its bounded `ReservationTable` (`@form(hashmap)` keyed by `auction_id`) — tentative on
  bid, upgraded on award, released by every loser at once, pruned on expiry. The gateway's `NodeDirectory`
  remembers each winning `node_id -> transfer_url`, so downloads always target the exact node holding the blob.
  With `DEPOT_NATS_URL` unset the auctioneer is disabled and the router keeps its static `node_id` / `node_url`
  fallback, which keeps broker-less unit tests green.

---

## 2. Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto)  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                      `PriorityLevel`), `@wire_case` enums, `x?: T`, presigned ticket wire
                                      records (`UploadTicketReq/Resp`, `CommitNotice`, `DownloadTicketResp`,
                                      `NodeStats`), placement auction wire records (`PlacementBidReq`,
                                      `PlacementBid`, `PlacementAwarded`, `BidReply`), SHA-256, canonical
                                      signing payloads, the pure scorer `choose_winning_bid`, and the topics
                                      `ObjectChanged`, `PlacementAward`, `BidRequested`, `BidOffered`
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
                        placement/    @sealed Auctioneer — the NATS scatter-gather placement auction
                                      (`NatsClient` + `new_inbox()`, bounded 32-bid window, `bid_window_ms`),
                                      the ONE publisher of `proto::PlacementAward`
                        router/       @sealed StorageRouter (@form(lru_cache) meta + idempotency caches,
                                      auctioneer, bounded `NodeDirectory` (node_id -> transfer_url),
                                      quota gate before mint, on_failure restart, bus publisher, api DepotApi)
                        nodestore/    @sealed NodeEngine (three drivers, TicketGate, AuditRing ring buffer,
                                      ReplicationQueue heap, bounded `ReservationTable` holds, ObjectChanged /
                                      PlacementAward subscriber) + @sealed NodeHttp (`std::http::Handler`:
                                      /healthz, /node/stats, /u/:ticket_id, /d/:ticket_id)

Layer 2 (binaries ⊥)    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest + fallback:,
                                      nats::NatsAdapter bindings, 127.0.0.1:8095, ZERO backends import)
                        node/         main locus StorageNode (`adopt DepotNodeLaw`, std::http::Server with
                                      NodeHttp on 127.0.0.1:8096, pinned `NatsConn` + `NatsBidder`,
                                      nats::NatsAdapter bindings — boots in any order)

Layer 3 (Multi-Σ)       fleet/        fleet locus DepotFleet (1× gateway + 2× node over NATS,
                                      verified end-to-end by `hale fleet check ./fleet`)
```

### Seed Inventory

| Seed | Layer | Key Hale Constructs | Gate |
|---|---|---|---|
| `proto/` | 0 (`Σ-proto`) | `ByteCount` (`quantity Int in B`), `ItemCount`, `PriorityLevel`, `@wire_case(snake)`, `x?: T`, ticket + auction wire records, four `topic`s, `choose_winning_bid`, SHA-256 + canonical payloads | `hale check --units` · `hale test` |
| `policy/` | 0 (`Law`) | `DepotBase extends std::law::Standard`, `DepotGatewayLaw`, `DepotNodeLaw`, shared `net_g` | `hale doc ./policy` · `hale check --matrix .` |
| `tickets/` | 1 (`Σ`) | `@sealed`, `std::secret::Signer`, `@form(lru_cache)` single-use tickets, RFC 3986 URL builders | `hale check` · `hale test` |
| `catalog/` | 1 (`Σ`) | `@sealed`, `@form(hashmap)`, `@form(vec)`, `ByteCount` `closure`, atomic JSON save | `hale check` · `hale test` |
| `backends/` | 1 (`Σ`) | `@sealed`, mount sentinel, `.staging/` rename, binary `put_bytes`/`get_bytes`, AWS SigV4 (`reveal_text()` + `std::hex::encode`) | `hale check` · `hale test` |
| `placement/` | 1 (`Σ`) | `@sealed`, `nats::NatsClient` + `new_inbox()`, bounded bid window, `proto::PlacementAward` publisher, broker-less `enabled()` fallback | `hale check` · `hale test` |
| `router/` | 1 (`Σ`) | `@sealed`, `@form(lru_cache)`, bounded `NodeDirectory`, auction-before-mint, `on_failure`, `bus publish`, `api DepotApi` (no drivers) | `hale check` · `hale test` |
| `nodestore/` | 1 (`Σ`) | `@sealed`, `@form(ring_buffer)`, `@form(heap)` (`Duration`), bounded `ReservationTable` holds, `bus subscribe`, `std::http::Handler` (`body_bytes`, raw response) | `hale check` · `hale test` |
| `gateway/` | 2 (`Σ.root`) | `main locus`, `adopt DepotGatewayLaw`, `http::Rest` + `fallback:`, `nats::NatsAdapter` bindings, pinned `NatsConn`, split `placement` pools | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `node/` | 2 (`Σ.root`) | `main locus`, `adopt DepotNodeLaw`, `std::http::Server`, pinned `NatsConn` + `NatsBidder`, `nats::NatsAdapter` bindings | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `fleet/` | 3 (`Multi-Σ`) | `fleet locus`, `replicas(1)` + `replicas(2)`, `nats::NatsAdapter` bindings, cross-binary fleet `claims` | `hale fleet check ./fleet` |

### Compiler-Proven Shared Constitution (`policy/law.hl`)

Architectural laws are defined **once** in [`policy/law.hl`](./policy/law.hl) and bound to every binary entrypoint
in [`hale.toml`](./hale.toml) (`[environments.depot]` enforces `DepotBase`, which extends `std::law::Standard`).
Neither `gateway/main.hl` nor `node/main.hl` duplicates inline claims; inspect the rendered constitution straight
from source with:

```sh
hale doc ./policy
hale check --matrix .
```

### Vendored NATS Transport (`[deps] pond`)

The cross-binary bus is **not** hand-rolled: `hale.toml` pins `pond` (`hale-lang/pond`, `realtime/nats`) and
`hale fetch` writes `hale.lock` plus `vendor/pond/` (git-ignored). `placement/`, `gateway/`, `node/` and `fleet/`
import `vendor/pond/realtime/nats` for `nats::NatsClient` (the auctioneer's scatter-gather with `new_inbox()`),
`nats::NatsConn` (the pinned connection that drains `NatsOutbound` and dispatches inbound subjects back onto the
local bus) and `nats::NatsAdapter` (the transport binding in each `bindings { }` block). Unit tests use
`nats::NatsFake`, so `hale test` needs no broker.

---

## 3. Quickstart: Verify, Build & Run

### Run Every Compiler Gate & Unit Test Suite

```sh
# 0. Fetch the vendored NATS transport (`[deps] pond` in hale.toml -> vendor/pond)
hale fetch

# 1. Verify the shared constitution matrix across every entrypoint + audit compile-time units
hale check --matrix .
hale check --units ./proto

# 2. Typecheck & unit-test all Layer 0/1 seeds (silent stdout on pass; no broker needed)
hale test ./proto
hale test ./tickets
hale test ./catalog
hale test ./backends
hale test ./placement
hale test ./router
hale test ./nodestore

# 3. Strict architecture & law verification (MUST report 0 findings)
hale verify ./gateway
hale verify ./node

# 4. Build native binaries
hale build ./gateway
hale build ./node

# 5. Verify multi-binary fleet topology & cross-binary claims (gw-0 -> nd-0, nd-1 over NATS)
hale fleet check ./fleet

# 6. Verify the Hale Agent Handbook (v3.2) recipes, units, matrix & hat token budgets
sh handbook/verify_handbook.sh
```

### Run the Live Fleet Locally (NATS broker, any boot order)

The cross-binary bus is NATS (`nats::NatsAdapter`), so there is **no unix socket and no boot order**: start a
broker, then the gateway and any number of storage nodes in whatever order suits you.

```sh
# 1. A NATS broker (any local/remote one; the smoke suite boots an ephemeral Docker one)
docker run --rm -d -p 127.0.0.1:4222:4222 nats:2.11-alpine

# 2. Prepare local storage roots and a simulated mount share with sentinel
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

# 3. Start the control-plane gateway (HTTP API + status index on 127.0.0.1:8095)
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_CATALOG_FILE=/tmp/depot-catalog.json \
DEPOT_NATS_URL=nats://127.0.0.1:4222 \
DEPOT_NODE_ID=node-1 \
DEPOT_NODE_URL=http://127.0.0.1:8096 \
./gateway/gateway &

# 4. Start a storage node (it bids in the placement auction and holds reservations)
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_NATS_URL=nats://127.0.0.1:4222 \
DEPOT_NODE_ID=node-1 \
DEPOT_NODE_PORT=8096 \
DEPOT_NODE_PUBLIC_URL=http://127.0.0.1:8096 \
DEPOT_NODE_CAPACITY_BYTES=1073741824 \
DEPOT_GATEWAY_URL=http://127.0.0.1:8095 \
DEPOT_LOCAL_ROOT=/tmp/depot-local \
DEPOT_MOUNT_DIR=/tmp/depot-mount \
./node/node &
```

Both binaries read `DEPOT_TICKET_SECRET` through `std::secret::Signer` — the same key signs and verifies the
one-time transfer tickets and the node's commit receipts.

**Environment variables:**

| Variable | Binary | Meaning |
|---|---|---|
| `DEPOT_NATS_URL` | gateway, node | NATS broker URL (default `nats://127.0.0.1:4222`); an empty value disables the auctioneer and keeps the static `node_id` / `node_url` fallback |
| `DEPOT_NODE_PUBLIC_URL` | node | The base URL a node advertises in its `PlacementBid` (default `http://127.0.0.1:<port>`), so the gateway mints transfer URLs straight at it |
| `DEPOT_NODE_CAPACITY_BYTES` | node | Advertised capacity in bytes (default `1GiB`); a non-positive or unparseable value refuses to boot rather than quietly advertising `1GiB` |
| `DEPOT_NODE_PORT` / `DEPOT_NODE_ID` / `DEPOT_GATEWAY_URL` | node | Listen port (default `8096`), node identity (default `node-1`), commit-receipt target (default `http://127.0.0.1:8095`) |
| `DEPOT_LOCAL_ROOT` / `DEPOT_MOUNT_DIR` | node | Local disk root and mounted-share root (defaults `/tmp/depot-local`, `/tmp/depot-mount`) |
| `DEPOT_CATALOG_FILE` / `DEPOT_NODE_URL` | gateway | Catalog snapshot path and the static fallback node URL used when no broker is configured |
| `DEPOT_TICKET_SECRET` | gateway, node | The shared HMAC key, read directly by `std::secret::Signer` |

### Run the Live End-to-End Smoke Suite (191 Assertions, 2 Nodes)

```sh
sh smoke_e2e.sh
```

`smoke_e2e.sh` boots an ephemeral Docker NATS broker (or uses `DEPOT_NATS_URL` when already set), then the
gateway on `:8095` and **two** live storage nodes — `node-1` on `:8096` (local ready, mount **unmounted**,
capacity `1KiB`) and `node-2` on `:8097` (local ready, mount **mounted**, capacity `1MiB`) — and exercises:

- **The v2 contract:** health & stats on `:8095`, `:8096`, `:8097`, bucket CRUD, `POST /api/uploads` -> direct
  raw `PUT` to the winning node's `upload_url` -> catalog lists the object, upload replay (`410`), tampered
  sig/params (`403`), wrong size/sha256 (`400`), pre-upload quota rejection (`422`), duplicate
  `idempotency_key` (`409`), `GET /api/objects/{bucket}/{key}` -> direct `GET` on `download_url` -> exact bytes
  + `ETag`, download replay (`410`), Mount round-trip then removing `.depot-mounted` -> `503 BackendDown`
  without corrupting the catalog, `DELETE` (`204`) -> async blob removal on `$LOCAL_ROOT` with `/node/stats`
  `delete_events >= 1`, and a gateway restart reloading the catalog and minting fresh working download URLs.
- **The v2.1 auction contract:** a `mount` bucket routes automatically to `node-2` (the only node with a live
  mount); a `local` bucket routes to `node-2` on headroom (`1MiB > 1KiB`) while `node-1` releases its tentative
  hold (`active_reservations == 0`, `reserved_bytes == 0`) and `node-2` records `auctions_won >= 1`, with the
  download URL pointing directly at `:8097`; minting an upload ticket without uploading holds `reserved_bytes`
  / `active_reservations` on the winning node until the commit, then drops back to `0`; and stopping `node-2`
  fails over cleanly to `node-1` (`:8096`). `/api/stats` reports `auctions_run`.

### HTTP API Surface

**Control-plane gateway (`127.0.0.1:8095`)** — metadata, quotas, ticket minting; never touches blobs:

| Method & Path | Handler | Notes |
|---|---|---|
| `GET /healthz` | `DepotFallback` | `200` `{"ok":true,"service":"depot"}` |
| `GET /` | `DepotFallback` | Compact HTML status & API index |
| `GET /api/stats` | `StorageRouter` | Catalog counts + `default_node_id`, `default_node_url`, `tickets_minted`, `commits_recorded`, `auctions_run` |
| `GET /api/buckets` | `StorageRouter` | List all configured buckets |
| `POST /api/buckets` | `StorageRouter` | Create bucket (`201`; `backend`: `local \| mount \| object`, `storage_class`: `hot \| warm \| cold`) |
| `GET /api/buckets/{name}` | `StorageRouter` | Fetch bucket config & usage |
| `PATCH /api/buckets/{name}` | `StorageRouter` | Partial update (`storage_class?`, `backend?`, `max_bytes?`) |
| `DELETE /api/buckets/{name}` | `StorageRouter` | Delete empty bucket (`204`; `409` if non-empty) |
| `GET /api/buckets/{name}/objects` | `StorageRouter` | List object metadata in bucket |
| `POST /api/uploads` | `StorageRouter` | Run a placement auction, then mint a one-time presigned upload URL targeting the winning node (`201`; quota gate before mint, `409` duplicate idempotency key, `503` when no node bids) |
| `POST /api/commits` | `StorageRouter` | Record a node's signed commit receipt (`200` -> `ObjectMeta`, resolving `node_url` from `NodeDirectory`) |
| `GET /api/objects/{bucket}/{key}` | `StorageRouter` | Mint a one-time presigned download URL aimed at the exact node holding the blob (`200` -> `DownloadTicketResp`) |
| `DELETE /api/objects/{bucket}/{key}` | `StorageRouter` | Delete object metadata (`204`; node purges the blob asynchronously) |

**Storage node (default `127.0.0.1:8096`)** — owns the drivers, the blob bytes and its reservation holds:

| Method & Path | Notes |
|---|---|
| `GET /healthz` | `200` `{"ok":true,"service":"depot-node","node_id":"..."}` |
| `GET /node/stats` | `200` JSON `NodeStats` (driver health, event counters, `used_tickets`, upload/download counts, plus `capacity_bytes`, `used_bytes`, `reserved_bytes`, `active_reservations`, `bids_sent`, `auctions_won`) |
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

`depot` currently ships a complete, verified vertical slice of the control plane, storage node, drivers, laws, a
NATS placement-auction transport and a replication event bus. Next milestones toward a daily-driver storage
service for the Hale ecosystem:

1. **Streaming & Range reads:** chunked/multipart uploads, `Range` reads, and optional S3-compatible auth so
   existing S3 CLI/SDK clients can talk directly to a storage node.
2. **Active tiering in `nodestore/`:** turn the `ReplicationQueue` (`@form(heap)`) into an active background
   worker that mirrors `Hot` objects across tiers (`Local` -> `Mount` -> `Object`), executes lifecycle
   transitions (`Hot` -> `Warm` -> `Cold`), and runs periodic SHA-256 bit-rot verification.
3. **Replica-aware placement & read-through caching:** let the auction weight a bucket's replica count so reads
   survive an offline mount share or cold-tier latency via local cache promotion.
4. **Live Web Console on `fallback:`:** replace the minimal HTML index in `gateway/main.hl` with an interactive
   browser console showing bucket utilization, live node health, object browser, and recent replication activity.

---

## 5. `depot` as an Agentic Training & Evaluation Ground

Because Hale is out-of-distribution for frontier and local models alike, simple CRUD toy benchmarks saturate too
early. `depot` was specifically engineered as a **multi-seed, multi-binary, compiler-verified evaluation ground**
that stresses every hard dimension of autonomous software engineering at once:

- **Architectural decomposition & seam discipline** across 11 seeds (`SPEC.md` -> `SEAMS.md` -> parallel workers
  -> integration -> E2E QA).
- **Compile-time law proving** (`hale verify` `0 findings`, `adopt`, `forbid reaches ... avoiding`,
  `effects(secret_use)`, `placement` sync/async I/O separation, `hale fleet check`).
- **Real systems engineering edge cases** (atomic same-mount staging, mount-sentinel liveness, AWS SigV4
  byte/HMAC crypto under secret taint analysis, one-time HMAC ticket replay protection, scatter-gather placement
  auctions over a vendored NATS client, short-lived reservation holds with expiry pruning, bus-delivery
  scheduling on a cooperative pool and `pinned` loci).

### Using `depot` to Benchmark New Models, Hats, or Harnesses

`depot` supports three repeatable benchmark tiers against the same objective oracle (`hale test` + `hale verify`
`0 findings` + `hale fleet check` + `smoke_e2e.sh`):

1. **Single-seed slice (10–25 min):** Keep `proto/` and `SEAMS.md` fixed; wipe `catalog/` (stateful `@form` +
   `closure` + persistence) or `backends/` (FS + Mount + SigV4 crypto + secrets) and benchmark a single model/prompt.
2. **Integration & law-proving slice (10–15 min):** Keep Layers 0–1 fixed; wipe `placement/`, `router/`,
   `nodestore/`, `gateway/`, `node/`, and `fleet/` and measure how cleanly a model composes `main locus`,
   `claims`, `placement`, and `fleet locus`.
3. **Full clean-room team run (4 stages):** Start from [`SPEC.md`](./SPEC.md) alone in a fresh worktree and score
   wall time, total rounds, compile errors, `Toolchain::doc` lookups, seam defects, `hale verify` findings, and
   `smoke_e2e.sh` pass rate.
