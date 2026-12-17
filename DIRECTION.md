# Depot Direction & Roadmap to `1.0`

Depot is a multi-host, tier-aware object storage system written in [Hale](https://hale-lang.org). It separates a metadata control plane (`gateway/`) from per-host storage capacity (`node/`), letting clients transfer bytes directly to and from storage nodes using one-time HMAC-signed presigned URLs.

## Current State (Pre-`1.0`)

Depot ships a complete, compiler-verified vertical slice (single gateway + NATS + N storage nodes):

- **Control plane (`gateway/` + `router/` + `admin/` + `placement/` + `catalog/` + `tickets/`):** Bucket/object metadata, byte quotas, idempotency keys, lazy-loaded atomic catalog snapshots, `std::secret::Signer`-backed one-time presigned transfer tickets, scatter-gather NATS placement auctions (`placement::Auctioneer`), `NodeDirectory` download targeting with `last_seen`, operator bearer auth (`OperatorBearer`: standalone `DEPOT_OPERATOR_TOKEN`, Habitat `HALE_SECRET_OPERATOR_TOKEN`, or open dev mode), single-origin binary-safe static SPA serving (`StaticUi` + `takeover_raw`), Prometheus `/metrics`, SSE `/admin/v1/events` (`event: ready`), and Habitat `[dna]` / `[dna.ui.admin]` / `[dna.secrets.operator-token]` manifest. Owns zero storage drivers and makes zero outbound HTTP dials (`policy/law.hl`).
- **Storage node (`node/` + `nodestore/` + `backends/`):** Vendor-neutral tiers (`local`, `mount` with `.depot-mounted` liveness law + same-mount atomic staging, `object` with AWS SigV4, plus open `Other(String)` catch-all), bounded `@form(hashmap)` `ReservationTable` tentative/awarded holds, pinned `NatsBidder` over vendored `hale-lang/pond/realtime/nats`, NUL-safe raw binary transfers, signed `CommitNotice` receipts, and async NATS `ObjectChanged` / `PlacementAward` handling.
- **Verification:** `hale check --matrix .` (`8/8`, 0 warnings), `hale check --units ./proto`, `0` `hale verify` findings on both binaries, `hale fleet check ./fleet` (1 gateway + 2 nodes over NATS), 8/8 per-seed `hale test`, and `232/232` live 2-node Docker NATS E2E assertions (`smoke_e2e.sh`).

---

## Roadmap to `1.0`

Target for **`1.0`**: a rock-solid, daily-driver storage service for a workstation, homelab, or small cluster — **single gateway + NATS + N storage nodes**, running cleanly standalone or inside a `hale habitat` deployment.

### 1. Node Transfer Completeness (`Range`, `HEAD`, Conditional GET, Richer Node Health)
- **`HEAD /d/:ticket_id` & `Range` / `206 Partial Content` on downloads:** Support `Accept-Ranges: bytes`, RFC 9110 single-range `Range: bytes=start-end` / `bytes=start-` / `bytes=-suffix` (`206 Partial Content` + `Content-Range`, `416 Range Not Satisfiable`), `If-None-Match` (`304 Not Modified`), and `HEAD` metadata/size probes without spending a single-use download ticket prematurely (or via bounded multi-range download tickets).
- **Large-file / chunked transfer path:** Multipart upload sessions (`POST /api/multipart` → presigned part uploads → `POST /api/multipart/{id}/complete` / `abort`) so multi-hundred-MB and multi-GB files don't require single monolithic in-memory buffers.

### 2. Live Admin Plane & Browser Console (`ui/`)
- **Live activity feed & `/admin/v1/*` completeness:** Record a bounded recent-activity ring (`ObjectChanged` + placement awards) on the gateway, expose `GET /admin/v1/activity`, and keep `GET /admin/v1/events` open (or backed by a mounted `ws::Hub` / SSE push loop) so admin UIs receive real-time mutations instead of polling.
- **Browser Admin UI (`ui/`):** Build the single-origin admin console on the **Hale UI kit** (`@hale/tokens` + `@hale/components`), served directly by `gateway` via `DEPOT_UI_DIR`:
  1. **Overview:** bucket/object/byte totals, ticket & commit counters, known nodes, live activity stream.
  2. **Buckets & Objects:** create/patch/delete buckets, quota utilization bars, object browser, direct-to-node presigned upload/download and delete.
  3. **Nodes:** live node directory, `last_seen`, tier health (`local` / `mount` / `object`), capacity and active reservations.

### 3. Operational & Habitat Polish
- **CLI flags & clean config:** Standard flags (`--bind`, `--nats`, `--catalog`, `--ui`, `--port`, etc.) alongside env vars, clear startup logging, and graceful shutdown (`SIGTERM`/`SIGINT` draining cleanly).
- **Deployment packaging:** Working standalone `docker-compose.yml` + Habitat per-host node declaration (`[dna.host.node]`) so a multi-node cluster boots with one command standalone or grafted into a Habitat.

---

## Explicitly Post-`1.0`

Not needed for `1.0`; keep the core simple until `1.0` is proven in daily use:

- Multi-gateway HA catalog clustering (Postgres via `pond/pq` or JetStream KV).
- Multi-datacenter / cross-site replication and erasure coding.
- Active background tier migration (`Hot` → `Warm` → `Cold`) and periodic bit-rot scrubbing.
- S3-compatible wire proxy in front of `gateway`/`node`.
