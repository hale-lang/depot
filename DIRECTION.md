# Depot Direction & Roadmap to `1.0`

Depot is a multi-host, tier-aware object storage system written in [Hale](https://hale-lang.org). It separates a metadata control plane (`apps/gateway/`) from per-host storage capacity (`apps/node/`), letting clients transfer bytes directly to and from storage nodes using one-time HMAC-signed presigned URLs.

## Current State (Pre-`1.0`)

Depot ships a complete, compiler-verified vertical slice (single gateway + NATS + N storage nodes):

- **Control plane (`apps/gateway/` + `lib/{router,admin,placement,catalog,tickets}/`):** Bucket/object metadata, byte quotas, idempotency keys, lazy-loaded atomic catalog snapshots, `std::secret::Signer`-backed one-time presigned transfer tickets, scatter-gather NATS placement auctions (`placement::Auctioneer`), `NodeDirectory` download targeting with `last_seen`, operator bearer auth (`OperatorBearer`: standalone `DEPOT_OPERATOR_TOKEN`, Habitat `HALE_SECRET_OPERATOR_TOKEN`, or open dev mode), single-origin binary-safe static SPA serving (`StaticUi` + `takeover_raw`), Prometheus `/metrics`, SSE `/admin/v1/events` (`event: ready`), and Habitat `[dna]` / `[dna.ui.admin]` / `[dna.secrets.operator-token]` manifest. Owns zero storage drivers and makes zero outbound HTTP dials (`policy/law.hl`).
- **Storage node (`apps/node/` + `lib/{nodestore,backends}/`):** Vendor-neutral tiers (`local`, `mount` with `.depot-mounted` liveness law + same-mount atomic staging, `object` with AWS SigV4, plus open `Other(String)` catch-all), bounded `@form(hashmap)` `ReservationTable` tentative/awarded holds, pinned `NatsBidder` over vendored `hale-lang/pond/realtime/nats`, NUL-safe raw binary transfers (plus `HEAD`, `Range`/`206`/`416`, and `If-None-Match`/`304`), signed `CommitNotice` receipts, and async NATS `ObjectChanged` / `PlacementAward` handling.
- **Verification:** `hale check --matrix .` (`8/8`, 0 warnings), `hale check --units ./proto`, `0` `hale verify` findings on both binaries, `hale fleet check ./fleet` (1 gateway + 2 nodes over NATS), 8/8 per-seed `hale test`, and `413/413` live 2-node Docker NATS E2E assertions (`smoke_e2e.sh`, incl. §11e live admin plane, node CORS and the real console, and §11f CLI flags, graceful shutdown and packaging).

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

### 3. Operational & Habitat Polish — **DONE**
- **CLI flags & clean config:** both binaries parse `--help` / `-h` (usage on stdout, exit 0) plus the same configuration surface as the env vars — gateway `--bind`, `--nats`, `--catalog`, `--ui`, `--node-id`, `--node-url`, `--operator-token`; node `--port`, `--nats`, `--node-id`, `--public-url`, `--gateway-url`, `--local-root`, `--mount-dir`, `--capacity-bytes` — in both `--flag value` and `--flag=value` form. A flag beats the matching `DEPOT_*` env var, which beats the certified default; an empty flag value switches the subsystem off (`--nats ""` disables NATS, `--ui ""` disables the static UI). Each binary prints exactly one non-secret `msg=startup …` line (`bind`, `nats`, `catalog`, `ui_enabled`, `auth_required` for the gateway; `port`, `node_id`, `nats`, `public_url`, `gateway_url`, `local_root`, `mount_dir`, `capacity_bytes` for the node) and never logs the operator token or ticket secret. `dissolve()` stops the gateway's `ws::Hub` and logs `shutdown complete`; `SIGTERM` drains both binaries to exit 0 in under a second.
- **Deployment packaging:** a standalone `docker-compose.yml` (gateway `:8095` + `node-1` `:8096` + `node-2` `:8097` with named volumes and healthchecks, `nats` opt-in under the `broker` profile, zero hardcoded secrets — `.env.example` documents every knob), a multi-stage `Dockerfile` that builds both binaries from a released Hale `v0.52.0` and ships a slim non-root runtime, and the Habitat per-host node declaration `[dna.host.node]` in `hale.toml` (`platforms`, `inputs`, `api_service`, `service = "depot-node-{id}"`, install/uninstall via `apps/node/install.sh`, which supports `--plan` dry-runs).
- **Verified:** `smoke_e2e.sh` §11f boots a gateway and a node strictly through CLI flags on scratch ports (`--nats ""`, conflicting `DEPOT_*` env vars to prove flag precedence), asserts secret-free startup lines, `/healthz` + `/node/stats` on the CLI-named node, SIGTERM teardown to exit 0 with shutdown logged, `sh -n apps/node/install.sh`, the `--plan` dry-run, and `docker compose -f docker-compose.yml config -q`. The full 2-node run is green (`413` passed, `0` failed).

---

## Explicitly Post-`1.0`

Not needed for `1.0`; keep the core simple until `1.0` is proven in daily use:

- Multi-gateway HA catalog clustering (Postgres via `pond/pq` or JetStream KV).
- Multi-datacenter / cross-site replication and erasure coding.
- Active background tier migration (`Hot` → `Warm` → `Cold`) and periodic bit-rot scrubbing.
- S3-compatible wire proxy in front of `gateway`/`node`.
