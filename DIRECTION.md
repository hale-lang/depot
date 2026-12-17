# Depot Direction & Roadmap

Depot is a multi-host, tier-aware object storage system written in [Hale](https://hale-lang.org). It separates a stateless/metadata control plane (`gateway/`) from per-host storage capacity (`node/`), letting clients stream bytes directly to and from storage nodes using one-time HMAC-signed presigned transfer URLs.

## Where Depot Stands (v2.2)

- **Control plane (`gateway/` + `router/` + `admin/` + `placement/` + `catalog/` + `tickets/`):** Owns bucket/object metadata, quotas, idempotency, lazy-loaded atomic catalog snapshots, `std::secret::Signer`-backed one-time presigned transfer tickets, `placement::Auctioneer` scatter-gather NATS placement auctions, `NodeDirectory` per-node download targeting with `last_seen`, operator bearer auth (`OperatorBearer`, standalone `DEPOT_OPERATOR_TOKEN` or Habitat `HALE_SECRET_OPERATOR_TOKEN`), single-origin binary-safe static SPA serving (`StaticUi` + `takeover_raw`), Prometheus `/metrics` (`DepotMetrics`), SSE `/admin/v1/events`, and `[dna]` / `[dna.ui.admin]` / `[dna.secrets.operator-token]` Habitat organism metadata. Holds zero storage drivers and makes zero outbound HTTP dials (proven by `policy/law.hl`).
- **Per-host storage node (`node/` + `nodestore/` + `backends/`):** Owns vendor-neutral storage tiers (`local`, `mount` with `.depot-mounted` liveness law + same-mount atomic staging, `object` with AWS SigV4, plus open `Other(String)` catch-all), bounded `@form(hashmap)` `ReservationTable` tentative/awarded holds, pinned `NatsBidder` over vendored `hale-lang/pond/realtime/nats`, NUL-safe raw binary HTTP transfers (`req.body_bytes` / `takeover_raw`), signed `CommitNotice` receipts, and NATS `ObjectChanged`/`PlacementAward` consumption.
- **Verified architecture:** Shared `policy/law.hl` constitution enforced across all entrypoints via `hale check --matrix .` (`8/8`), compile-time units (`ByteCount`, `ItemCount`, `PriorityLevel`, `Duration`, `Time`), `0` `hale verify` findings on both binaries, `hale fleet check ./fleet` (1 gateway + 2 storage nodes over `NatsAdapter`), **8/8 per-seed `hale test`**, and **232/232 live 2-node Docker NATS E2E assertions** (`smoke_e2e.sh`).

---

## Completed Milestones

### v2.1 — NATS Bus & Scatter-Gather Placement Auctions (`pond/realtime/nats`) *(SHIPPED)*

Single-machine local storage is just a filesystem; Depot's real target is multi-host storage across a cluster over NATS.

- **Vendor `hale-lang/pond` (`realtime/nats`):** Pin `pond` in `hale.toml` `[deps]` + `hale.lock` (`hale fetch`) and import `vendor/pond/realtime/nats` (`NatsConn`, `NatsAdapter`, `NatsClient`, `NatsFake`).
- **Move cross-binary bus to NATS:** Replace `unix("/tmp/depot-events.sock")` with `nats::NatsAdapter` + `nats::NatsConn` so `gateway` and any number of `node` daemons can join/leave in any boot order across hosts.
- **Placement auction with short-lived node reservations:**
  1. On `POST /api/uploads`, `gateway` broadcasts `PlacementBidReq` (`auction_id`, `bucket`, `key`, `backend`, `size`, `storage_class`) on NATS (`depot.placement.bid`) with a unique reply inbox (`nats::new_inbox()`) and short collection window.
  2. Each `node` whose requested `BackendKind` is healthy/mounted and whose `free_bytes - reserved_bytes >= size` takes a short tentative hold (`bid_ttl`, e.g. `2s`) in a bounded `@form(hashmap)` `ReservationTable` and replies with `PlacementBid { auction_id, node_id, transfer_url, free_bytes, active_transfers }`.
  3. `gateway` scores the collected bids deterministically (healthy backend + sufficient headroom, preferring highest headroom / lowest active load), mints the one-time HMAC `PUT` URL targeting the winning node's `transfer_url`, and publishes `PlacementAwarded`:
     - **Losers** immediately drop their tentative hold (and auto-expire on `bid_ttl` if a message is missed).
     - **Winner** upgrades its hold to the ticket TTL, releasing on commit or expiry.
  4. `ObjectMeta` records `node_id` and `node_url` (or resolves `node_id` -> `transfer_url`) so `GET /api/objects/{bucket}/{key}` mints a one-time `GET` URL straight to the holding node.
- **Testing:** Deterministic broker-less unit tests via `nats::NatsFake` + live multi-node E2E (`smoke_e2e.sh` running NATS + 1 `gateway` + **2 live `node`s**, proving routing across heterogeneous backends/capacities, mount-down avoidance, reservation accounting, and delete propagation).

### v2.2 — Admin Plane, Metrics & Habitat Organism Seam *(SHIPPED)*

Made Depot a first-class standalone & `hale habitat`-ready service on a single origin (`127.0.0.1:8095`):

- **Habitat manifest (`hale.toml` `[dna.*]`):** `[dna]` (`needs`/`brings`), `[dna.ui.admin]` (`label = "depot admin"`, `service = "gateway"`, `path = "/"`, `login = "operator-token"`), and `[dna.secrets.operator-token]` (`kind = "drawn"`, `readers = ["gateway"]`, `person = "read"`), read via `std::secret::Credential { vault: std::env::var("HALE_SECRET_OPERATOR_TOKEN") }` with standalone `DEPOT_OPERATOR_TOKEN` fallback (or open dev mode when neither is configured).
- **Layer-1 `admin/` seed & router snapshots:** `@sealed OperatorBearer`, `@sealed StaticUi` (traversal `400`, `/assets/*` immutable caching, SPA fallback to `index.html`, binary-safe `takeover_raw` streaming for `.woff2`/NUL bytes), `@sealed DepotMetrics` (`std::metrics::Registry` Prometheus exposition), and `StorageRouter.list_nodes()` / `admin_status()` with `NodeDirectory.last_seen`.
- **Single-front gateway (`GatewayFront`):** Serves `/healthz`, `/metrics`, bearer-gated `/admin/v1/{status,nodes,events}` (SSE `std::http::SseWriter`), and static SPA UI alongside `/api/*` with `0` `hale verify` findings and lazy non-blocking `BucketCatalog` snapshot loading (`ensure_loaded()`).

---

## Next Milestones

### v2.3 — Admin UI (Built on the Hale UI Kit)

- **Shared visual system:** Build `ui/` on the domain-agnostic **Hale UI kit** (`@hale/tokens` — 7 themes including `carbon`, `paper`, high-contrast, `blueprint`, `VFD`, `ledger` — and `@hale/components` React 19 laboratory-instrument primitives: `Shell`, `RailNav`, `Panel`, `Table`, `Detail`, `Form`, `SchemaForm`, `Gauge`, `Sparkline`, `Status`, `States`), either consumed from a shared `hale-lang/ui` package once extracted from `voice/ui/packages/` or synced cleanly as workspace packages.
- **OpenAPI-driven client:** Generate TypeScript types and client directly from Depot's `hale check --api` OpenAPI export so contract drift is a compile error.
- **Standalone + Habitat:** Same single-origin static bundle served by `gateway` at `/` works out of the box locally (`DEPOT_UI_DIR`), in Docker Compose, and linked from Habitat's dashboard with `operator-token` sign-in.
- **Initial screens:**
  1. **Overview:** bucket/object/byte totals, ticket & commit counters, active storage nodes, live event feed.
  2. **Buckets & Objects:** CRUD buckets (`local` / `mount` / `object` / `Other`), quota usage bars, object browser, direct-to-node presigned upload/download and delete.
  3. **Nodes & Placement:** live storage nodes, per-tier liveness (`local_ok` / `mount_ok` / `object_configured`), active space reservations, replication queue depth, auction outcomes.
  4. **Activity / Audit:** live SSE feed of `ObjectChanged`, auction awards, and quota/backend alerts.

---

## Longer-Term Open Questions

- **Commit transport:** Keep synchronous `POST /api/commits` for immediate read-after-write consistency, or move commits to NATS request-reply so `node` never needs outbound HTTP reachability to `gateway`?
- **Replica placement:** Select 1 primary + `k-1` secondary nodes up front in `PlacementAwarded`, or keep primary placement 1-node and let the node's `ReplicationQueue` replicate asynchronously on `ObjectChanged`?
- **Catalog HA:** Keep JSON snapshot persistence (`DEPOT_CATALOG_FILE`) for single-gateway deployments, and put `BucketCatalog` behind a persistence seam ready for Postgres (`pond/pq`) or JetStream KV in multi-gateway deployments.
