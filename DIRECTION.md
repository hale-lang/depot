# Depot Direction & Roadmap to `1.0`

Depot is a multi-host, tier-aware object storage system written in [Hale](https://hale-lang.org). It separates a metadata control plane (`apps/gateway/`) from per-host storage capacity (`apps/node/`), letting clients transfer bytes directly to and from storage nodes using one-time HMAC-signed presigned URLs.

## Current State (Pre-`1.0`)

Depot ships a complete, compiler-verified vertical slice (single gateway + NATS + N storage nodes):

- **Control plane (`apps/gateway/` + `lib/{router,admin,placement,catalog,tickets}/`):** Bucket/object metadata, byte quotas, idempotency keys, lazy-loaded atomic catalog snapshots, `std::secret::Signer`-backed one-time presigned transfer tickets, scatter-gather NATS placement auctions (`placement::Auctioneer`), `NodeDirectory` download targeting with `last_seen`, operator bearer auth (`OperatorBearer`: standalone `DEPOT_OPERATOR_TOKEN`, Habitat `HALE_SECRET_OPERATOR_TOKEN`, or open dev mode), single-origin binary-safe static SPA serving (`StaticUi` + `takeover_raw`), Prometheus `/metrics`, SSE `/admin/v1/events` (`event: ready`), and Habitat `[dna]` / `[dna.ui.admin]` / `[dna.secrets.operator-token]` manifest. Owns zero storage drivers and makes zero outbound HTTP dials (`policy/law.hl`).
- **Storage node (`apps/node/` + `lib/{nodestore,backends}/`):** Vendor-neutral tiers (`local`, `mount` with `.depot-mounted` liveness law + same-mount atomic staging, `object` with AWS SigV4, plus open `Other(String)` catch-all), bounded `@form(hashmap)` `ReservationTable` tentative/awarded holds, pinned `NatsBidder` over vendored `hale-lang/pond/realtime/nats`, NUL-safe raw binary transfers (plus `HEAD`, `Range`/`206`/`416`, and `If-None-Match`/`304`), signed `CommitNotice` receipts, and async NATS `ObjectChanged` / `PlacementAward` handling.
- **Verification:** `hale check --matrix .` (`8/8`, 0 warnings), `hale check --units ./proto`, `0` `hale verify` findings on both binaries, `hale fleet check ./fleet` (1 gateway + 2 nodes over NATS), 8/8 per-seed `hale test`, and `354/354` live 2-node Docker NATS E2E assertions (`smoke_e2e.sh`, incl. §11e live admin plane, node CORS and the real console).

---

## Roadmap to `1.0`

Target for **`1.0`**: a rock-solid, daily-driver storage service for a workstation, homelab, or small cluster — **single gateway + NATS + N storage nodes**, running cleanly standalone or inside a `hale habitat` deployment.

### 1. Node Transfer Completeness (`Range`, `HEAD`, Conditional GET, Richer Node Health) — **DONE**
- **`HEAD` / `Range` / `If-None-Match`:** `HEAD /d/:ticket_id` probes without burning the single-use ticket, RFC 9110 `Range: bytes=start-end` / `start-` / `-suffix` (`206 Partial Content` + `Content-Range`, `416 Range Not Satisfiable`), and `If-None-Match` (`304 Not Modified`) are shipped and covered in `smoke_e2e.sh`.
- **Multipart upload sessions (shipped):** `POST /api/multipart` mints a session on the winning node; presigned part PUTs (`/mp/:upload_id/:part_number`), `POST /api/multipart/:id/complete` and `DELETE /api/multipart/:id` assemble or purge staged parts (staging dir purged on both), so multi-hundred-MB files never need one monolithic in-memory buffer. Covered by `smoke_e2e.sh` §11d (assembly, tampered signature 403, wrong sha 400, replay 410, abort purge).

### 2. Live Admin Plane & Browser Console (`ui/`) — **DONE**
- **Live activity feed & `/admin/v1/*`:** the gateway's `StorageRouter` records a bounded recent-activity ring (`bucket_created` / `bucket_patched` / `bucket_deleted` / `put` / `deleted` / `multipart_created` / `multipart_aborted`) and publishes each mutation on `proto::AdminActivity`; a mounted `ws::Hub` at `/admin/v1/ws` (fail-closed `admin::OperatorBearer`, `bound: 64`, `on_full: drop_old`) streams it live to operator consoles. `GET /admin/v1/activity` replays the ring and `GET /admin/v1/events` (SSE) emits `event: ready` (`AdminStatusResp`) then `event: activity` (`AdminActivityResp`).
- **Browser Admin UI (`ui/`, shipped):** a zero-build, CSP-safe console on the **Hale UI kit** seven-theme token set (carbon, paper, contrast, contrast-light, blueprint, vfd, ledger), served by `gateway` via `DEPOT_UI_DIR=./ui`:
  1. **Overview:** bucket/object/byte totals, ticket & commit counters, known nodes, live WS badge and live activity stream.
  2. **Buckets & Objects:** create/patch/delete buckets, quota utilization gauges, object browser, direct-to-node presigned upload (browser `crypto.subtle` SHA-256) / download and delete.
  3. **Nodes:** live node directory, `last_seen`, and a live `/node/stats` probe.
  4. **Activity:** replay plus the live WS stream with a kind filter.
- **Node CORS:** the storage node answers `OPTIONS` preflight with `204` + `Access-Control-*` allow headers and carries them on JSON and raw transfer answers, so browser uploads/downloads go straight to the node.
- **Verified:** `smoke_e2e.sh` §11e boots the real console and exercises the live WS feed, SSE, CORS preflight and console assets; the full 2-node run is green (`354` passed, `0` failed).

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
