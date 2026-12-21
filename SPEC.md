# `depot` (pre-1.0) — Control-Plane Gateway + Storage Nodes in Hale (`Local` + `Mount` + `Object`), NATS Placement Auctions, Admin Plane & Habitat Manifest

**Goal:** Build **Depot**, an idiomatic multi-seed + multi-binary Hale object storage system that splits the
**control plane** (`gateway/`) from per-host **storage capacity** (`node/`, absorbing the former `replicator/`)
using **one-time HMAC-signed presigned transfer URLs** that clients redeem directly against storage nodes, with
**scatter-gather placement auctions over NATS** (`placement/`) and **short-lived node reservation holds**
(`nodestore/`) picking which node serves each upload.

**Preserved across the split:**
- Compile-time strong unit types (`ByteCount`, `ItemCount`, `PriorityLevel`, `Duration`, `Time`)
- Open vendor-neutral `@wire_case(snake) BackendKind = enum { Local, Mount, Object, Other(String) \`json:",other"\`, }`
- Shared constitution in `policy/law.hl` + `hale.toml` `--matrix`
- `handbook/` untouched (`sh handbook/verify_handbook.sh` stays green)

**NATS transport & placement auctions:**
- **Vendored NATS transport:** `hale.toml` pins `pond` (`hale-lang/pond`, `realtime/nats`); `hale fetch` writes
  `hale.lock` and `vendor/pond/` (git-ignored). Gateway and nodes bind `proto::ObjectChanged` and
  `proto::PlacementAward` through `nats::NatsAdapter` with a `pinned` `nats::NatsConn` — **no `unix` socket, so
  the binaries boot in ANY order** and nodes join or leave at will.
- **Scatter-gather placement auction** (`placement/`): `POST /api/uploads` scatters `proto::PlacementBidReq` on
  `depot.placement.bid` with a fresh `nats::new_inbox()` reply subject, collects `proto::PlacementBid` replies for
  `bid_window` (a `Duration`, at most 32 bids), and hands them to the pure scorer `proto::choose_winning_bid`.
- **Short-lived reservation holds** (`nodestore/`): a bounded `@form(hashmap)` `ReservationTable` keyed by
  `auction_id` — tentative on bid, upgraded to `awarded` on winning, released immediately by every loser, pruned
  on expiry, and released again when the upload commits.
- **`NodeDirectory`** (`router/`): a bounded `@form(hashmap)` of winning `node_id -> transfer_url`, so downloads
  always target the exact node holding the blob (`ObjectMeta.node_url`).
- **2-node live E2E:** `smoke_e2e.sh` boots an ephemeral Docker NATS broker plus one gateway and **two** nodes
  (`node-1` unmounted / `1KiB`, `node-2` mounted / `1MiB`).

**Admin plane, metrics & Habitat organism seam:**
- **Operator admin plane + `admin/` seed (Layer 1):** four focused `@sealed` loci — `OperatorBearer` (a
  `std::api::BearerSource`: exact `Authorization: Bearer <token>` gate, standalone dev mode when no token is
  configured, keeping the credential in `std::secret::Credential`), `AdminRoles` (a `std::api::RoleSource` for the
  role `admin` — the deployment answers the membership question the `requires:` rows ask), `StaticUi` (pure
  static file resolver with traversal rejection) and `DepotMetrics` (Prometheus text exposition).
- **Declarative admin surface:** `api DepotApi` declares `GET /admin/v1/status`, `GET /admin/v1/nodes` and
  `GET /admin/v1/activity` as ordinary rows carrying `requires: [admin]`, plus the six routing-v1 rows
  (`GET/POST /admin/v1/routes`, `GET/PATCH/DELETE /admin/v1/routes/{id}`, `POST /admin/v1/routes/explain`) with
  the same `requires: [admin]`; the gateway's `http::Rest` names
  `principals: OperatorBearer`, `roles: AdminRoles` and `anonymous: "public"`, so the compiler enforces the gate
  (`403` for an anonymous caller whose `public` principal holds no `admin` role, `401` for a bad bearer, `200`
  for an operator bearer). The one live feed is the mounted `ws::Hub` at `/admin/v1/ws`, whose
  `proto::AdminActivity` binding carries the same `requires: [admin]`, `bound: 64`, `on_full: drop_old`. The
  redundant `/admin/v1/events` SSE endpoint is **removed**.
- **Admin-configured payload routing (`routing-v1`):** an operator declares `proto::RoutingRule`s (match
  predicates `bucket` / `key_prefix` / `content_type_prefix` / `payload_kind` / `min_size`..`max_size`; target
  `backend` / `storage_class` / `preferred_node`; `priority` 1..10, `enabled`) that decouple a client's
  *semantic* `payload_kind` from whichever storage plane is currently active. Resolution is pure and
  deterministic (`proto::resolve_route` — lowest priority wins, ties on the lexicographically smallest rule id,
  disabled rules skipped, no match = `matched: false` with `reason: "bucket default"`), so
  `POST /admin/v1/routes/explain` is a true dry run. Uploads and multipart sessions resolve against the live
  rule set, pin the plane (`preferred_node` through `proto::choose_winning_bid_for` when auctions run, else
  the `NodeDirectory`), and the committed `ObjectMeta` records `payload_kind` and `routed_by` while keeping its
  own `backend` / `node_url` — so cutting a payload kind to a different plane leaves objects already committed
  on the old one downloadable. The operator console draws the rule table, the new-rule form and the Explain
  dry-run at `/routes`.
- **Single-origin gateway (`:8095`):** `/healthz` (always open) and `/metrics` (Prometheus `text/plain;
  version=0.0.4`) plus the `StaticUi` SPA remain what `DepotFallback` serves — **only** those, with zero auth or
  secret handles — while every `/admin/v1/*` path and every `/api/*` path is a declarative `DepotApi` row walked
  through the `http::Rest` exposure's own `principals:` / `roles:` seams.
- **`GatewayFront` — one edge locus:** the gateway's whole edge surface (router, operator bearer, static UI,
  metrics, `DepotFallback`) lives in a single child locus `GatewayFront`, exposed by one `api::serve` on
  `127.0.0.1:8095` (`placement { front: cooperative(pool = edge) where async_io; conn: pinned; }`) — the router is
  no longer a separate pooled locus, so all edge traffic crosses one locus boundary.
- **Lazy `BucketCatalog` loading:** the snapshot is read on the **first** public catalog call (`ensure_loaded()`
  latch), never in `birth()`, so a hosting locus (`api::serve` / `std::http::Server`) never performs blocking
  `std::io::fs::read_file` at birth. Bad/absent snapshot files still start empty.
- **`NodeDirectory` observability:** entries carry `last_seen: Time` (refreshed on every `remember_node`), and
  `StorageRouter` exposes the pure queries `list_nodes() -> AdminNodesResp` and
  `admin_status(auth_required, ui_enabled) -> AdminStatusResp` for the admin plane and `/metrics`.
- **Habitat organism manifest (`hale.toml`):** `[dna]` (`needs = ["nerves"]`, `brings = ["broker"]`),
  `[dna.ui.admin]` (`label`, `service = "gateway"`, `path = "/"`, `login = "operator-token"`) and
  `[dna.secrets.operator-token]` (`kind = "drawn"`, `readers = ["gateway"]`, `person = "read"`) — the gateway reads
  the vault slot `HALE_SECRET_OPERATOR_TOKEN` directly into the `std::secret::Credential` that `OperatorBearer`
  holds.
- **8-seed test matrix + live E2E checks:** `proto`, `tickets`, `catalog`, `backends`, `placement`, `router`,
  `nodestore`, `admin`; `smoke_e2e.sh` runs the live suite to **0 failed** (its own run log prints the total).

> **Single Source of Truth for Architectural Laws:** Do NOT copy architectural claims into prose or inline binary
> blocks — every law is declared once in [`policy/law.hl`](./policy/law.hl) (`hale doc ./policy`) and enforced
> across every binary entrypoint via [`hale.toml`](./hale.toml) (`hale check --matrix .`).
> **Handbook:** every engineer on this repo has the **Hale Agent Handbook (v3.6)** in `handbook/`
> (`handbook/HANDBOOK.md`, `handbook/topics/*.md`, `handbook/recipes/`). Read ONLY the relevant handbook nodes and
> use **`Toolchain::doc`** for exact stdlib signatures. Always use **`Toolchain::check`**, **`Toolchain::verify`**,
> **`Toolchain::test`**, **`Toolchain::build`**, and **`Toolchain::fmt`**.

---

## Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto):  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                       `PriorityLevel`), `@wire_case` enums, `x?: T`, presigned ticket
                                       wire records, placement auction wire records (`PlacementBidReq`,
                                       `PlacementBid`, `PlacementAwarded`, `BidReply`), the pure scorer
                                       `choose_winning_bid` + `choose_winning_bid_for`, routing-v1 records
                                       (`RoutingRule` / `CreateRoutingRule` / `PatchRoutingRule` /
                                       `RoutingRuleList` / `RouteExplainReq` / `RouteDecision`) and the pure
                                       `validate_rule_id` / `validate_payload_kind` / `rule_matches` /
                                       `resolve_route`, topics `ObjectChanged` / `PlacementAward` /
                                       `BidRequested` / `BidOffered`, SHA-256 + canonical payloads
                         policy/       Shared constitutions (`DepotBase extends std::law::Standard`
                                       -> `DepotGatewayLaw`, `DepotNodeLaw`) + `net_g`
Layer 1 (domain Σ):      tickets/      @sealed TicketSigner (HMAC-SHA256 via std::secret::Signer),
                                       @sealed TicketGate (signer + single-use UsedTickets LRU),
                                       RFC 3986 upload/download URL builders, commit receipts
                         catalog/      @sealed BucketCatalog (@form(hashmap), @form(vec) journal,
                                       `ByteCount` conservation closure, atomic save, routed
                                       `RouteTable` CRUD)
                         backends/     @sealed LocalBackend, @sealed MountBackend (sentinel + same-mount
                                       `.staging/`), @sealed ObjectBackend (AWS SigV4 + std::secret::Credential);
                                       string AND binary (`put_bytes`/`get_bytes`) I/O
                         placement/    @sealed Auctioneer — NATS scatter-gather (`NatsClient` + `new_inbox()`,
                                       bounded 32-bid window), the ONE `proto::PlacementAward` publisher
                         router/       @sealed StorageRouter (@form(lru_cache) meta + idempotency caches,
                                       auctioneer, bounded `NodeDirectory`, quota gate BEFORE minting,
                                       on_failure restart, bus publisher, `api DepotApi`)
                                       — imports ONLY proto/catalog/tickets/placement (no drivers!)
                         nodestore/    @sealed NodeEngine (three drivers, TicketGate, AuditRing ring buffer,
                                       ReplicationQueue heap, bounded `ReservationTable` holds, ObjectChanged /
                                       PlacementAward subscriber) + @sealed NodeHttp (`std::http::Handler`:
                                       /healthz, /node/stats, /u/:ticket_id, /d/:ticket_id)
                         admin/        @sealed OperatorBearer (`std::api::BearerSource`), @sealed AdminRoles
                                       (`std::api::RoleSource`, role `admin`), @sealed StaticUi (SPA static
                                       resolver, traversal-safe), @sealed DepotMetrics (Prometheus exposition)
Layer 2 (binaries ⊥):    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest +
                                       roles:/principals:/anonymous:/hubs: + fallback:, declarative
                                       `requires: [admin]` admin rows, ONE `GatewayFront` edge locus,
                                       nats::NatsAdapter bindings, pinned NatsConn, 127.0.0.1:8095)
                         node/         main locus StorageNode (`adopt DepotNodeLaw`, std::http::Server with
                                       NodeHttp on 127.0.0.1:8096, pinned NatsConn + NatsBidder,
                                       nats::NatsAdapter bindings — boots in ANY order)
Layer 3 (Multi-Σ):       fleet/        fleet locus DepotFleet (1× gateway + 2× node over NATS,
                                       verified by `hale fleet check ./fleet`)
```

**Vendored dependency:** `[deps] pond = { git = "https://github.com/hale-lang/pond", rev = "..." }` in
`hale.toml`; `hale fetch` clones `vendor/pond/` (git-ignored) and writes `hale.lock`. `placement/`, `gateway/`,
`node/` and `fleet/` import `vendor/pond/realtime/nats` (`NatsClient`, `NatsConn`, `NatsAdapter`, and `NatsFake`
for broker-less unit tests).

**Removed:** `replicator/` — its event-audit and replication-queue duties now live in `nodestore/`'s
`NodeEngine` inside the storage node, and `DepotReplicatorLaw` is replaced by `DepotNodeLaw`. Also removed:
the `unix("/tmp/depot-events.sock")` bus binding and the node-before-gateway boot order it forced.

---

## Seed-by-Seed Specification

### 1. `proto/` (Layer 0 — PURE `Σ-proto` ONLY! NO publishing loci!)
Keep `proto/` free of publishing loci so subscriber binaries (`node/`) importing `proto/` never pull publisher
declarations into their fleet topology!

- **Compile-time units & bounded types (no raw `Int` for domain quantities/counts/priorities):**
  - `unit B; unit KiB = 1024 B; unit MiB = 1024 KiB; unit GiB = 1024 MiB; type ByteCount = quantity Int in B;`
    (`0KiB` for zero bytes; `100MiB` default quota).
  - `type ItemCount = Int { range: 0..1_000_000_000; }` (`fits in: u32`).
  - `type PriorityLevel = Int { range: 1..=10; }` (`fits in: u8`, validated automatically on JSON decode).
- `BackendKind`: `@wire_case(snake) type BackendKind = enum { Local, Mount, Object, Other(String) \`json:",other"\`, };`
  — wire values `"local"` / `"mount"` / `"object"`; an unknown backend name (e.g. `"azureblob"`) decodes to
  `Other(name)` and re-encodes to the identical wire string (forward-compatible).
- `StorageClass`: `@wire_case(snake) type StorageClass = enum { Hot, Warm, Cold };`
- `BucketConfig`: `name`, `storage_class` (default `Hot`), `backend` (default `Local`), `max_bytes` (default
  `100MiB`), `used_bytes` (`0KiB`), `object_count` (`0`), `created_at`, `updated_at`.
- `CreateBucket`: `name`, `storage_class` (default `Hot`), `backend` (default `Local`), `max_bytes` (default
  `100MiB`).
- `PatchBucket`: `name`, `storage_class?`, `backend?`, `max_bytes?`.
- `BucketKey`: `name`.
- `ObjectMeta`: `id` (canonical `"<bucket>/<key>"`), `bucket`, `key`, `size`, `sha256`, `content_type`,
  `backend`, **`node_id: String = "node-1"`** (the storage node holding the blob), **`node_url: String =
  "http://127.0.0.1:8096"`** (the base URL of that node, so a download always targets it), the routing
  provenance `payload_kind: String = ""` and `routed_by: String = ""` (the semantic kind the client named and
  the rule id that placed the blob), `created_at`, `updated_at`.
- `ObjectKeyReq`: `bucket`, `key`.
- `UploadTicketReq`: `bucket`, `key`, `size: ByteCount`, `sha256`, `content_type = "application/octet-stream"`,
  `payload_kind: String = ""`, `idempotency_key?`.
- `UploadTicketResp`: `ticket_id`, `method` (`"PUT"`), `upload_url`, `node_id`, `backend`,
  `storage_class: StorageClass = Hot`, `matched_rule_id: String = ""`, `expires_at: Time`.
- `CommitNotice`: `ticket_id`, `bucket`, `key`, `size`, `sha256`, `content_type`, `backend`, `node_id`,
  `exp_unix: Int`, `sig: String` (the node's HMAC receipt back to the gateway).
- `DownloadTicketResp`: `meta: ObjectMeta`, `method` (`"GET"`), `download_url`, `ticket_id`, `node_id`,
  `expires_at: Time`.
- **Placement auction wire records:**
  - `PlacementBidReq`: `auction_id`, `bucket`, `key`, `backend: BackendKind`, `size: ByteCount`,
    `storage_class: StorageClass`, `reply_to`, `bid_ttl: Duration = 2s`.
  - `PlacementBid`: `auction_id`, `node_id`, `transfer_url`, `backend: BackendKind`, `free_bytes: ByteCount`,
    `reserved_bytes: ByteCount`, `active_transfers: ItemCount`.
  - `PlacementAwarded`: `auction_id`, `winner_node_id`, `ticket_id`, `bucket`, `key`, `size: ByteCount`,
    `ticket_ttl: Duration = 300s`.
  - `BidReply`: `reply_to`, `bid: PlacementBid` (the node-local lateral handoff to `NatsBidder`).
- `NodeStats`: `node_id`, `local_ok`, `mount_ok`, `object_configured`, `total_events`, `put_events`,
  `delete_events`, `queued_jobs`, `used_tickets`, `uploads_completed`, `downloads_completed`, plus the
  capacity/reservation gauges `capacity_bytes: ByteCount = 0KiB`, `used_bytes: ByteCount = 0KiB`,
  `reserved_bytes: ByteCount = 0KiB`, `active_reservations: ItemCount = 0`, `bids_sent: ItemCount = 0`,
  `auctions_won: ItemCount = 0`.
- `BucketList`: `total`, `buckets: bounded[BucketConfig; 64]`.
- `ObjectList`: `bucket`, `total`, `objects: bounded[ObjectMeta; 256]`.
- `DepotStats` (pure control plane): `buckets`, `objects`, `total_bytes`, `default_node_id`, `default_node_url`,
  `tickets_minted`, `commits_recorded`, `auctions_run: ItemCount = 0`.
- **Admin-Configured Payload Routing (`routing-v1`) wire records:**
  - `RoutingRule`: `id`, `name = ""`, `priority: PriorityLevel = 5`, `enabled: Bool = true`, the match
    predicates `bucket = ""`, `key_prefix = ""`, `content_type_prefix = ""`, `payload_kind = ""`,
    `min_size: ByteCount = 0KiB`, `max_size: ByteCount = 0KiB`, the target plane `backend: BackendKind = Local`,
    `storage_class: StorageClass = Hot`, `preferred_node = ""`, and the server-managed `created_at` /
    `updated_at`.
  - `CreateRoutingRule`: the same fields and defaults without the timestamps. `PatchRoutingRule`: `id` plus
    every field as `x?: T` (so `has_<field>` flags an explicit empty string = clear the predicate, `max_size: 0`
    = no upper bound). `RoutingRuleKey`: `id`. `RoutingRuleList`: `total: ItemCount`, `rules: bounded[RoutingRule; 64]`.
  - `RouteExplainReq`: `bucket`, `key = ""`, `size: ByteCount = 0KiB`, `content_type =
    "application/octet-stream"`, `payload_kind = ""` — a dry-run upload request.
  - `RouteDecision`: `matched: Bool`, `rule_id = ""`, `rule_name = ""`, `priority: PriorityLevel = 10`,
    `backend: BackendKind = Local`, `storage_class: StorageClass = Hot`, `preferred_node = ""`, `reason = ""`.
- `AdminStatusResp` gains the additive `routing_rules: ItemCount = 0` gauge; `MultipartCreateReq` gains
  `payload_kind: String = ""` and `MultipartCreateResp` gains `storage_class: StorageClass = Hot` +
  `matched_rule_id: String = ""`.
- **Pure routing helpers:** `validate_rule_id(id) -> Bool` (2..64 chars, `[a-z0-9]` first, then
  `[a-z0-9._-]`, and the literal `explain` is reserved for the dry-run path), `validate_payload_kind(k) -> Bool`
  (empty, or 1..64 chars in the same alphabet), `route_copy(r) -> RoutingRule` (explicit field-by-field copy so
  the catalog's selection pass raises no hot-path copy finding), `rule_matches(rule, req) -> Bool` (`enabled`
  AND every non-empty predicate: exact `bucket`, `starts_with` on `key_prefix` / `content_type_prefix`, exact
  `payload_kind`, `req.size >= min_size`, and `req.size <= max_size` only when `max_size > 0KiB`), and
  `resolve_route(rules, req, default_backend, default_class) -> RouteDecision` — lowest `priority` number wins,
  ties break on the lexicographically smallest rule id (`str_less`), disabled rules never match, and with no
  match it returns `matched: false` with `reason: "bucket default"` echoing the bucket's own plane.
  `choose_winning_bid_for(bids, required, preferred_node) -> PlacementBid fallible(DepotError)` delegates to
  `choose_winning_bid` when `preferred_node` is empty and otherwise restricts to that node's bid with
  sufficient headroom, failing `BackendDown` when it is absent.
- `Empty { }`
- `DepotError`: `@not_found NotFound(String)`, `@conflict Conflict(String)`, `Invalid(String)`,
  `QuotaExceeded(String)`, `BackendDown(String)`, `Internal(String)`.
- `ObjectEvent`: `bucket`, `key`, `kind` (`"put" | "deleted"`), `backend`, `size`, `sha256`, `priority = 5`,
  `target_delay = 5s`.
- `topic ObjectChanged { payload: ObjectEvent; subject: "depot.object.changed"; }`
- `topic PlacementAward { payload: PlacementAwarded; subject: "depot.placement.awarded"; }`
- `topic BidRequested { payload: PlacementBidReq; subject: "depot.internal.bid.req"; }` and
  `topic BidOffered { payload: BidReply; subject: "depot.internal.bid.reply"; }` — the node-local lateral handoff
  between the `pinned` `NatsBidder` and `NodeEngine` (no cross-pool calls).
- **Pure scorer `choose_winning_bid(bids: bounded[PlacementBid; 32], required_size: ByteCount) -> PlacementBid
  fallible(DepotError)`:** filters eligible bids (`len(transfer_url) > 0` and `free_bytes - reserved_bytes >=
  required_size`), then picks the highest available headroom, tie-breaking on the fewest `active_transfers` and
  finally the lexicographically smallest `node_id` (`bid_better` is the pure comparator). Fails
  `BackendDown("no eligible storage node bid")` when none qualify — so every caller that saw the same bids picks
  the same node.
- **Pure helpers in `proto/`:** `validate_bucket_name(s)` (lowercase ASCII `[a-z0-9-]`, 2..48 chars),
  `validate_object_key(k)` (1..256 codepoints, rejects leading `/`, `..`, backslash — blocks path traversal),
  `object_id(bucket, key) -> String`, `sha256_hex(data: String) -> String`,
  `sha256_bytes_hex(data: Bytes) -> String` (binary-safe), `validate_sha256_hex(s) -> Bool` (64 lowercase hex),
  `url_encode_query(s) -> String` (RFC 3986 query encoding, `/` -> `%2F`), and the shared canonical signing
  payloads `canonical_upload_payload`, `canonical_download_payload`, `canonical_commit_payload` (one
  newline-joined form per ticket kind; gateway mints and node verifies from the same builder).
- Tests in `proto/tests/proto_test.hl`: bucket/key validation (rejects `../etc/passwd`, `/abs`, empty),
  `sha256_hex` known vectors, `sha256_bytes_hex`, `validate_sha256_hex`, `url_encode_query` (`/` -> `%2F`,
  space -> `%20`, `+` -> `%2B`), `@wire_case` enum `parse`/`name`, `PatchBucket` `api_decode`, canonical payloads,
  and the auction scorer (`choose_winning_bid` headroom filtering, tie-breaking on `active_transfers` then
  `node_id`, ineligible bids with an empty `transfer_url`, and the zero-bid `BackendDown` failure). The
  routing-v1 block covers `validate_rule_id` / `validate_payload_kind` accept/reject tables, `route_copy`
  fidelity, `rule_matches` per predicate and conjunction, `resolve_route` priority order / id tie-break /
  disabled-rule skip / bucket-default fallback, `choose_winning_bid_for` pinned hit and pinned miss, and the
  wire defaults + PATCH presence flags of every new record.

### 2. `policy/` (Layer 0 — Shared Constitution; imports ONLY `../proto`)
- `group net_g = { std::http::* };` — the HTTP surface (`request`/`get`/`post`/`Client` plus the inbound server
  plumbing an `api::serve` exposure reaches). Claims quantify a `domain_g` (never `program`) against it, so the
  exposure itself is exempt while the control-plane domain loci are proven to dial nothing.
- `constitution DepotBase extends std::law::Standard`:
  - `domain_is_sealed: require sealed(all domain_g);`
  - `edge_never_touches_secrets: forbid reaches(edge_g, effects(secret_use));`
  - `isolated_never_dials_http: forbid reaches(no_net_g, net_g);`
- `group secret_vault_g = { std::secret::* };` — the gate that lets the gateway claim prove its domain reaches
  `std::http::*` ONLY through the stdlib secret vault's credential resolver (which calls the pure
  `std::http::parse_url` to split `HALE_VAULT_ADDR` — a string split, never a socket).
- `constitution DepotGatewayLaw extends DepotBase` (the control-plane `gateway/` binary):
  - `edge_never_bypasses_router_to_catalog: forbid reaches(edge_g, catalog_g) avoiding router_g;`
  - `gateway_domain_never_dials_http: forbid reaches(domain_g, net_g) avoiding secret_vault_g;` —
    control-plane domain loci (catalog, ticket signer, router, auctioneer) make **ZERO outbound HTTP calls**;
    clients talk directly to storage nodes through the presigned transfer URLs the gateway mints.
    **NATS transport note:** the auction and award announcements travel over NATS (`vendor/pond/realtime/nats`),
    whose `NatsClient` dials plain TCP via `std::io::tcp::*` — NOT `std::http::*` — so `net_g` still quantifies
    the HTTP surface alone and this claim holds unchanged. (`program` is NOT quantified against `std::http::*`
    because `http::Rest` itself lives in `std::http::*`.)
  - `one_object_event_publisher: count publishers(topic proto::ObjectChanged) == 1;`
- `constitution DepotNodeLaw extends DepotBase` (the storage `node/` binary; replaces `DepotReplicatorLaw`):
  - `node_listens: require subscribes(some domain_g, topic proto::ObjectChanged);`
  - `local_drivers_never_touch_secrets: forbid reaches(local_backends_g, effects(secret_use));`
  - `node_never_publishes_events: count publishers(topic proto::ObjectChanged) == 0;`
  - `node_never_publishes_awards: count publishers(topic proto::PlacementAward) == 0;` — the award is the
    control plane's verdict; a node only reacts to it (upgrading its own tentative hold when it won, releasing
    it when it lost).
- **`hale.toml`**: `[deps] pond = { git = "https://github.com/hale-lang/pond", rev = "..." }` (vendored into
  `vendor/pond/` by `hale fetch`); `[environments.depot] constitution = "DepotBase"`,
  `entrypoints = ["gateway", "node"]` (the former `"replicator"` entrypoint is gone); `[fleets] local = "fleet"`.
  **Habitat organism manifest:** `[dna] needs = ["nerves"]`, `brings = ["broker"]`; `[dna.ui.admin]`
  `label = "depot admin"`, `service = "gateway"`, `path = "/"`, `login = "operator-token"`;
  `[dna.secrets.operator-token]` `kind = "drawn"`, `readers = ["gateway"]`, `person = "read"` — the manifest's
  reader must actually read the slot, and `gateway/main.hl` does
  (`std::secret::Credential { vault: std::env::var("HALE_SECRET_OPERATOR_TOKEN") }` inside `OperatorBearer`).
  `hale check --matrix .` reports `8/8` (entrypoint, environment) pairs with the `[dna.*]` sections in place.

### 3. `tickets/` (Layer 1 — Shared One-Time HMAC Ticket Signing)
Imports `../proto`. The ONE shared signing module imported by BOTH the control plane (which mints) and the node
(which redeems and signs commit receipts).

- `@sealed locus TicketSigner` wrapping `std::secret::Signer { env_var: "DEPOT_TICKET_SECRET" }`: uses
  `ready()` / `sign` / `verify`, fails closed when the source is unset, never exposes raw key bytes.
  - `sign_hex(payload) -> String` / `verify_hex(payload, sig_hex) -> Bool` (hex-encoded HMAC-SHA256 via
    `std::hex::encode` / `std::hex::decode`, rejects non-64-hex and wrong-length MACs).
  - `sign_upload` / `verify_upload` / `upload_url` — `<node_url>/u/<ticket_id>?bucket=...&key=...&size=...&sha256=...&content_type=...&backend=...&node_id=...&exp=...&sig=...`
  - `sign_download` / `verify_download` / `download_url` — `<node_url>/d/<ticket_id>?bucket=...&key=...&sha256=...&backend=...&node_id=...&exp=...&sig=...`
  - `sign_commit` / `verify_commit` — the node's `CommitNotice` receipt, verified by the gateway router.
- `@form(lru_cache, cap = 512) locus UsedTickets` (`pool entries of SpentTicket indexed_by ticket_id;`) —
  single-use replay protection.
- `type TicketVerdict = enum { Accepted, BadSignature, Expired, AlreadySpent };`
- `@sealed locus TicketGate` owning `TicketSigner` + `UsedTickets`: `ready()`, `is_spent`, `spent_count`,
  `check_upload`, `check_download`, `consume` (false when already spent), `sign_commit`.
- Pure helper `expired(exp_unix: Int) -> Bool` (`std::time::unix(std::time::current()) >= exp_unix`).
- Tests in `tickets/tests/tickets_test.hl`: round-trip, tamper rejection on EVERY signed field, bad-hex
  rejection, expiry helper, RFC 3986 URL encoding, and unconfigured fail-closed behavior (using a temporary
  `key_file` signer).

### 4. `catalog/` (Layer 1 — `@sealed` Metadata, Quotas & Journal)
Imports `../proto`. Must NEVER touch `std::http::*` or `std::secret::*`.

- `@form(hashmap)` `BucketTable` (`pool entries of proto::BucketConfig indexed_by name;`).
- `@form(hashmap)` `ObjectTable` (`pool entries of proto::ObjectMeta indexed_by id;`).
- `@form(vec)` `CatalogJournal` (`heap items of JournalEntry;`) recording every catalog mutation.
- `@sealed locus BucketCatalog`:
  - `params`: `data_file: String = ""`, `total_used`, `total_limit`, `bytes_added`, `bytes_removed`, `buckets`,
    `objects`, `journal`.
  - `closure quota_conserved`: `self.total_used ~~ self.bytes_added - self.bytes_removed within 0KiB;` on
    `epoch tick;` — every mutation path moves both sides in lock-step; the router's `on_failure` restarts the
    catalog on a violation instead of silent quota drift.
  - Atomic JSON persistence (`mkdir_all` + `.tmp` + `rename`). **Lazy load:** the snapshot is read on the
    FIRST public call (`ensure_loaded()` latch), never in `birth()`, so a hosting locus never performs blocking
    `std::io::fs::read_file` at birth; a bad or absent file still starts empty.
  - Methods: `create_bucket`, `patch_bucket` (rejects shrinking `max_bytes` below `used_bytes` with `Conflict`),
    `get_bucket`, `list_buckets`, `delete_bucket` (rejects non-empty bucket with `Conflict`),
    `check_quota(bucket, key, new_size)` (accounts for overwriting an existing key), `record_put(meta)`,
    `get_object`, `list_objects`, `record_delete`, `stats()` -> `CatalogCounts` (buckets/objects/total_bytes),
    `object_count()`.
  - **Routing rule storage (`routing-v1`):** `@form(hashmap)` `RouteTable` (`pool entries of proto::RoutingRule
    indexed_by id;`) plus a `routes: RouteTable` param; the snapshot persists and reloads the rule set
    atomically (copies go through `proto::route_copy` so no hot-path copy finding is raised). CRUD methods
    (all latching `ensure_loaded()` first): `create_route(req) -> RoutingRule` (validates the id via
    `proto::validate_rule_id`, `payload_kind` via `proto::validate_payload_kind`, the bucket when non-empty,
    `min_size`/`max_size` non-negative and `min_size <= max_size` when `max_size > 0KiB`, and refuses an
    unknown backend kind; `409 Conflict` on a duplicate id or a 65th rule — the table is capped at 64 —
    journals `route_created`), `get_route(key) -> RoutingRule` (`404` missing), `list_routes() ->
    RoutingRuleList` (ascending `priority` then lexicographic id, via a bounded selection pass with
    `proto::route_copy`, zero bare `@unbounded`), `patch_route(req) -> RoutingRule` (same validation; `404`
    missing; an explicit empty string clears a predicate and `max_size: 0` removes the upper bound; journals
    `route_patched`), `delete_route(key) -> Empty` (`404` missing; journals `route_deleted`), `route_count() ->
    ItemCount`, and `snapshot_routes() -> bounded[RoutingRule; 64]` for the router's resolver.
- Tests in `catalog/tests/catalog_test.hl`: bucket CRUD, `PatchBucket` optional fields, quota enforcement +
  overwrite delta math, non-empty bucket delete rejection, persistence reload with `dissolve()` temp cleanup,
  and the routing table (CRUD, reload persistence, validation failures, sorted listing, clearing predicates
  through PATCH).

### 5. `backends/` (Layer 1 — `@sealed` Storage Drivers: `Local`, `Mount`, `Object`)
Imports `../proto`. **Both string AND binary-safe I/O** — the node's `NodeHttp` transfer routes use the binary
pair so NUL-bearing payloads survive.

- **`@sealed locus LocalBackend`** (`root_dir: String = "/tmp/depot-local"`):
  - `kind() -> BackendKind::Local`, `healthy() -> Bool`.
  - String API: `put(bucket, key, data) -> String` (returns `sha256_hex`), `get(bucket, key) -> String`.
  - **Binary API:** `put_bytes(bucket, key, data: Bytes) -> String` (atomic `.tmp` + `rename` via
    `std::io::fs::write_bytes`, returns `sha256_bytes_hex`), `get_bytes(bucket, key) -> Bytes` (via
    `std::io::fs::read_bytes`).
  - `head_size(bucket, key) -> ByteCount`, `remove(bucket, key)`; rejects invalid bucket/key via
    `proto::validate_*` on every entry point.
- **`@sealed locus MountBackend`** (`mount_dir: String = ""`, `sentinel_file: String = ".depot-mounted"`):
  - `kind() -> BackendKind::Mount`.
  - **Mount-liveness protection:** `healthy()` checks `len(mount_dir) > 0 && file_exists(mount_dir + "/" + sentinel)`.
    When the sentinel is missing, EVERY op fails **`BackendDown("mount unavailable")`** — never silently writing
    onto the local root disk.
  - **Same-mount atomic staging:** writes `<mount_dir>/.staging/<pid>-<seq>.tmp` inside the mount and `rename`s
    to `<mount_dir>/<bucket>/<key>` so renames never fail with `EXDEV`.
  - String API `put`/`get` and **binary API `put_bytes`/`get_bytes`** (same staging discipline), plus
    `head_size`, `remove`.
- **`@sealed locus ObjectBackend`** (`endpoint`, `region = "us-east-1"`, `access_key_id`,
  `secret: std::secret::Credential = std::secret::Credential { vault: "depot-object-secret" }`):
  - `kind() -> BackendKind::Object`; `configured() -> Bool`.
  - Pure helper `sigv4_auth_header(...) -> String` implementing AWS Signature Version 4 with
    `std::crypto::hmac_sha256`, `std::crypto::sha256`, `std::hex::encode`; the signing surface is gated on
    `BackendKind::Object` (a non-object kind fails `Invalid` and never touches the secret).
  - `put`/`get` (string) and **`put_bytes`/`get_bytes` (Bytes)** return `BackendDown("object backend not
    configured")` when unconfigured, else build the SigV4-signed `std::http::ClientRequest` (consuming
    `secret.reveal_text()` inline in the single wire statement) and call `std::http::request(...)`; `remove`.
- Tests in `backends/tests/backends_test.hl`: real Local put/get/head/delete + SHA-256 + traversal rejection,
  **binary `put_bytes`/`get_bytes` round-trip with a NUL-bearing payload** (Local + Mount), Mount unmounted
  (`BackendDown`) AND mounted atomic put/get/delete, ObjectBackend SigV4 vector + unconfigured `BackendDown`,
  temp cleanup in `dissolve()`.

### 6. `placement/` (Layer 1 — `@sealed Auctioneer`, the NATS Scatter-Gather Placement Auction)
Imports ONLY `../proto` and the vendored NATS client (`../vendor/pond/realtime/nats`) — no drivers, no catalog.

- `@sealed locus Auctioneer`:
  - `params`: `nats_url: String = ""`, `bid_window: Duration = 150ms`, `bid_subject: String =
    "depot.placement.bid"`, `auctions_run: proto::ItemCount = 0`, `last_error: String = ""`.
  - `bus { publish proto::PlacementAward; }` — the ONE publisher of that topic fleet-wide.
  - `enabled() -> Bool` (`len(self.nats_url) > 0`): an empty `nats_url` means "no broker", so the router keeps
    its static `node_id` / `node_url` fallback and broker-less unit tests stay green.
  - `run_auction(req: proto::PlacementBidReq) -> proto::PlacementBid fallible(proto::DepotError)`: opens
    `nats::NatsClient { url, name: "depot-gateway-auction" }`, mints a reply inbox with `nats::new_inbox()`,
    subscribes it (`sub_to(inbox, "")`), publishes the `PlacementBidReq` JSON with `reply = inbox`, flushes,
    then reads `read_msg(10ms)` in slices until the `bid_window` deadline elapses or 32 bids are collected — accepting
    ONLY replies whose `auction_id` matches (a late reply from an earlier auction can never sway this decision),
    pushing each through a copy helper (`bid_copy`) so no message buffer is aliased. Unsubscribes, closes the
    client, bumps `auctions_run`, and returns `decide(bids, req.size)`.
  - `decide(bids, required) -> PlacementBid fallible(DepotError)`: delegates to the pure
    `proto::choose_winning_bid` (`BackendDown("no eligible storage node bid")` when nobody qualifies).
  - `decide_for(bids, required, preferred_node) -> PlacementBid fallible(DepotError)`: the routing-v1
    pin — delegates to `proto::choose_winning_bid_for`, so a rule naming a `preferred_node` only considers
    that node's bid with sufficient headroom and fails `BackendDown` when it did not bid.
  - `run_auction_for(req, preferred_node) -> PlacementBid fallible(DepotError)`: the same scatter-gather with
    the preferred node threaded through (`run_auction(req)` delegates to `self.run_auction_for(req, "")`).
  - `publish_award(ev: proto::PlacementAwarded)`: `proto::PlacementAward <- ev;` — the gateway's
    `nats::NatsAdapter` binding carries it to the nodes, where the winner upgrades its tentative hold and every
    loser releases its hold at once.
  - Broker errors fail `BackendDown("placement broker unreachable: <detail>")` and are recorded in `last_error`.
  - Observability seam: `auctions_run_count()`.
- Tests in `placement/tests/placement_test.hl` (no live broker required — `nats::NatsFake`): auction scoring,
  headroom filtering, tie-breaking, zero-bid `BackendDown`, a broker-less `enabled() == false` auctioneer, and
  `decide_for` pinned hit and miss.

### 7. `router/` (Layer 1 — `@sealed` Control-Plane Policy Router + `api DepotApi`)
Imports ONLY `../proto`, `../catalog`, `../tickets`, `../placement` — **no `../backends` import, no storage drivers**.

- `@form(lru_cache, cap = 256)` `MetaCache` (`proto::ObjectMeta indexed_by id`) and `IdemCache`
  (`SeenPut { idempotency_key, object_id } indexed_by idempotency_key`).
- **`NodeDirectory`** — a bounded `@form(hashmap)` (`pool entries of NodeEntry indexed_by node_id;`, entry
  `{ node_id, transfer_url, last_seen: Time }` — `last_seen` refreshed on every `remember_node`) recording every
  node the control plane has seen win an auction, plus the static fallback node seeded in `birth()`. It is the
  ONLY place a `node_id` is turned back into a transfer URL. `StorageRouter` also exposes the pure admin queries `list_nodes() -> proto::AdminNodesResp` (copying each entry through a helper to avoid a
  hot-path copy) and `admin_status(auth_required, ui_enabled) -> proto::AdminStatusResp`.
- **`PendingRouteCache`** — `@form(lru_cache, cap = 256)` of `PendingRoute { ticket_id, storage_class,
  payload_kind, routed_by }`, so a `commit_upload` (or a multipart complete) recovers the routed plane the
  ticket was minted under and stamps `payload_kind` / `routed_by` onto `ObjectMeta`.
- `@sealed locus StorageRouter`:
  - Owns `catalog: catalog::BucketCatalog`, `signer: tickets::TicketSigner`, `meta_cache`, `idem`,
    `auctioneer: placement::Auctioneer = placement::Auctioneer { }` (its empty-`nats_url` default disables
    auctions), `directory: NodeDirectory`, `node_id = "node-1"`, `node_url = "http://127.0.0.1:8096"` (static
    fallback ONLY when auctions are disabled), `ticket_ttl: Duration = 300s`, counters (`tickets_minted`,
    `commits_recorded`, `auctions_run`, `cache_hits`, `cache_misses`, `seq`).
  - `birth()` seeds `remember_node(self.node_id, self.node_url)` into the directory, so a download for an object
    committed while auctions were disabled still resolves a node URL.
  - `bus { publish proto::ObjectChanged; }` — the ONE publisher fleet-wide.
  - `on_failure(c: catalog::BucketCatalog, err: ClosureViolation) { restart(c) for 3; }`
  - `backend_routable(kind)` — exhaustive `match` on `BackendKind` (`.Other(name)` -> `BackendDown`), no wildcard.
  - **Routing rule admin methods (`routing-v1`)** on the same locus: `list_routes() -> RoutingRuleList`,
    `create_route(req) -> RoutingRule` (validates `backend_routable` and records a `route_created` activity),
    `get_route(key) -> RoutingRule`, `patch_route(req) -> RoutingRule` (validates `backend_routable` when
    `req.has_backend` is set, records `route_patched`), `delete_route(key) -> Empty` (`route_deleted`), and
    `explain_route(req) -> RouteDecision` — validates the bucket and `payload_kind`, loads the bucket config,
    and resolves via `proto::resolve_route(self.catalog.snapshot_routes(), req, cfg.backend,
    cfg.storage_class)`. `admin_status` reports `routing_rules: self.catalog.route_count()`.
  - **`pick_node(bucket, key, size, decision)`** — the routed plane: with the auctioneer enabled it calls
    `self.auctioneer.run_auction_for(bid_req, decision.preferred_node)` with `decision.backend` /
    `decision.storage_class` and remembers the winner; with the auctioneer disabled it honors
    `decision.preferred_node` through `self.directory` (failing `BackendDown` when the node is unknown) and
    otherwise takes the static fallback with `decision.backend`.
  - **`POST /api/uploads`** (`request_upload`, `status: 201`) -> `UploadTicketResp`: validates bucket/key/
    sha256/size and `req.payload_kind` (`proto::validate_payload_kind`), computes the `RouteDecision` via
    `proto::resolve_route(self.catalog.snapshot_routes(), …, cfg.backend, cfg.storage_class)`, checks
    `self.backend_routable(decision.backend)`, rejects duplicate `idempotency_key` (`409 Conflict`), looks up
    the bucket (`404`), gates `catalog.check_quota` **BEFORE** auctioning (`422 QuotaExceeded`), records the
    idempotency key. It then calls `pick_node` with the decision, mints the one-time signed `PUT` URL
    targeting the winner's `transfer_url` signed for `decision.backend`, publishes `proto::PlacementAward`
    (`auction_id`, `winner_node_id`, `ticket_id`, `size`, `ticket_ttl`), bumps `auctions_run` when an
    auction ran, stores a `PendingRoute` in `self.pending_routes`, and returns `UploadTicketResp` carrying
    `storage_class` and `matched_rule_id`. `create_multipart` does the same (and remembers its `PendingRoute`
    for `complete_multipart`). A zero-bid auction fails `BackendDown` (`503`).
  - **`POST /api/commits`** (`commit_upload`, `200`) -> `ObjectMeta`: verifies the node's HMAC receipt via
    `TicketSigner::verify_commit` + expiry, re-checks quota, resolves `node_url` for the receipt's `node_id`
    from `NodeDirectory` (falling back to `self.node_url`) onto `ObjectMeta`, checks
    `self.backend_routable(notice.backend)` (the receipt's own backend — **not** `cfg.backend`), recovers
    `(storage_class, payload_kind, routed_by)` from `self.pending_routes` by `notice.ticket_id` (falling back
    to `(cfg.storage_class, "", "")`), stamps `payload_kind` / `routed_by` onto `ObjectMeta`, calls
    `catalog.record_put(meta)`, updates `MetaCache`, publishes `proto::ObjectChanged` (`kind: "put"`), returns
    `ObjectMeta`. Because the stamp follows the receipt, an object committed under an earlier rule keeps the
    plane it actually landed on and downloads from that node after the rule changes.
  - **`GET /api/objects/{bucket}/{key}`** (`get_object`, `200`) -> `DownloadTicketResp`: read-through
    `MetaCache`, mints a one-time signed `GET` URL aimed at the exact node holding the blob
    (`meta.node_url`, else the directory's URL for `meta.node_id`, else the static `node_url`).
  - **`DELETE /api/objects/{bucket}/{key}`** (`delete_object`, `status: 204`) -> `Empty`: removes from the
    catalog, evicts `MetaCache`, publishes `proto::ObjectChanged` (`kind: "deleted"`). Metadata only — the node
    purges the blob from its bus subscription.
  - Bucket control plane: `GET /api/stats` (`DepotStats`), `GET /api/buckets`, `POST /api/buckets` (`201`),
    `GET /api/buckets/{name}`, `PATCH /api/buckets/{name}`, `DELETE /api/buckets/{name}` (`204`),
    `GET /api/buckets/{name}/objects`.
  - Test seams: `cache_hit_count`, `cache_miss_count`, `idem_len`, `tickets_minted_count`,
    `commits_recorded_count`.
- `api DepotApi` (served by the gateway over `http::Rest`):
  the 11 object/bucket rows — `GET /api/stats`, `GET /api/buckets`, `POST /api/buckets` (201),
  `GET /api/buckets/{name}`, `PATCH /api/buckets/{name}`, `DELETE /api/buckets/{name}` (204),
  `GET /api/buckets/{name}/objects`, `POST /api/uploads` (201), `POST /api/commits`,
  `GET /api/objects/{bucket}/{key}`, `DELETE /api/objects/{bucket}/{key}` (204) — the four multipart rows
  (`POST /api/multipart` 201, `POST /api/multipart/{upload_id}/parts`,
  `POST /api/multipart/{upload_id}/complete`, `DELETE /api/multipart/{upload_id}`), the three admin snapshot
  rows (`GET /admin/v1/status`, `GET /admin/v1/nodes`, `GET /admin/v1/activity` — all `requires: [admin]`), and
  the **six routing-v1 rows**, each carrying `requires: [admin]`:
  `GET /admin/v1/routes` (`list_routes`), `POST /admin/v1/routes` (`create_route`, `status: 201`),
  `GET /admin/v1/routes/{id}` (`get_route`), `PATCH /admin/v1/routes/{id}` (`patch_route`),
  `DELETE /admin/v1/routes/{id}` (`delete_route`, `status: 204`) and `POST /admin/v1/routes/explain`
  (`explain_route`).
- Tests in `router/tests/router_test.hl`: upload ticket minting (quota gate before mint, duplicate idempotency
  409, `.Other(name)` BackendDown), commit receipt verification + `ObjectChanged` "put", download ticket minting
  with MetaCache read-through, delete + `ObjectChanged` "deleted", cache hit/miss counters, 404s, the routing
  CRUD and `explain_route`, single-shot and multipart routing override of the bucket default, `preferred_node`
  pinning, and the live cutover (object A committed under `local` before a rule, that rule routing new uploads
  to `mount`, object B committed under `mount`, both A and B minting downloads aimed at their original
  backends/nodes).

### 7. `nodestore/` (Layer 1 — Storage-Node Engine + One-Time Transfer HTTP Surface)
Imports ONLY `../proto`, `../backends`, `../tickets`. Split from `node/main.hl` for fast unit tests.

- **`@form(ring_buffer, cap = 64)` `AuditRing`** (`pool events of proto::ObjectEvent;`).
- **`@form(heap)` `ReplicationQueue`** (`heap jobs of proto::ObjectEvent ordered_by min target_delay;`).
- **`@sealed locus NodeEngine`** owns `LocalBackend`, `MountBackend`, `ObjectBackend`,
  `tickets::TicketGate` (the shared `TicketSigner` + the single-use `UsedTickets` LRU), `audit: AuditRing`,
  `queue: ReplicationQueue`, `node_id`, `gateway_url`, and counters (`total_events`, `put_events`,
  `delete_events`, `purged`, `uploads_completed`, `downloads_completed`).
  - `bus { subscribe proto::ObjectChanged as on_object; }`:
    - `"put"` -> records in `AuditRing` + `ReplicationQueue`.
    - `"deleted"` -> records in `AuditRing` + purges the blob from the matching backend (exhaustive `match` on
      `BackendKind`, discarding a missing blob).
  - Blob I/O (binary-safe, exhaustive over `BackendKind`): `write_blob(kind, bucket, key, data: Bytes,
    content_type) -> String`, `read_blob(kind, bucket, key) -> Bytes`, `remove_blob(...) -> Bool`; the
    `.Other(name)` arm fails `BackendDown("unknown backend: <name>")`.
  - `backend_servable(kind) -> Bool` (exhaustive).
  - Ticket surface delegating to the gate: `ticket_ready()`, `check_upload_ticket(...)`,
    `check_download_ticket(...)`, `consume_ticket(ticket_id) -> Bool`, `sign_commit(...)`.
  - `stats() -> proto::NodeStats` (`local_ok`, `mount_ok`, `object_configured` from the three drivers).
- **`@sealed locus NodeHttp`** (`std::http::Handler`) owns `engine: NodeEngine`:
  - `GET /healthz` -> `200 {"ok":true,"service":"depot-node","node_id":"..."}`
  - `GET /node/stats` -> `200` JSON `NodeStats`
  - **`PUT /u/:ticket_id`** — verifies HMAC sig (`403`), expiry (`410`), single-use `UsedTickets` (`410`),
    `len(req.body_bytes) * 1B == expected_size` & `sha256_bytes_hex(req.body_bytes) == expected_sha256` (`400`),
    writes raw bytes to the backend (`503` on `BackendDown`), marks the ticket consumed, signs & POSTs a
    `CommitNotice` to `<gateway_url>/api/commits` when `gateway_url` is non-empty (best-effort rollback unlink on
    commit error), returns `200` committed `ObjectMeta` JSON.
  - **`GET /d/:ticket_id`** — verifies HMAC sig (`403`), expiry (`410`), single-use (`410`), reads raw bytes
    from the backend (`404` / `503`), verifies SHA-256 (`500` on mismatch), marks the ticket consumed, returns
    `200` with the object's `content_type` and `ETag: "<sha256>"`. On a live connection the raw response frame
    (headers + exact bytes) is written straight to the socket so a NUL byte in the payload survives.
- Tests in `nodestore/tests/nodestore_test.hl`: binary blob round-trip across Local/Mount, exhaustive
  `BackendKind` dispatch (incl. `Other(name)` -> `BackendDown`), bus handling for `"put"`/`"deleted"`
  (AuditRing + ReplicationQueue + blob purge), and the `NodeHttp` routes: `/healthz`, `/node/stats`,
  `PUT /u/:ticket_id` (403 sig, 410 expiry, 410 replay, 400 size/sha256, 200 committed meta),
  `GET /d/:ticket_id` (200 bytes + ETag, 410 replay, 404 missing, 503 unmounted share), and unconfigured
  signer fail-closed (`503`).

### 7b. `admin/` (Layer 1 — Operator Admin Surface, Static UI Resolver & Metrics)
Imports `../proto` only — no catalog, no drivers, no `main locus`. Four focused, unit-testable `@sealed` loci
(the two auth seams the declarative admin surface names, plus the static resolver and metrics):

- **`OperatorBearer`** (`token: String = ""`, `vault_cred: std::secret::Credential = std::secret::Credential { }`,
  a `std::api::BearerSource`):
  - `auth_required() -> Bool` — true when either the inline `DEPOT_OPERATOR_TOKEN` or the Habitat vault slot
    `HALE_SECRET_OPERATOR_TOKEN` is configured.
  - `authorized(auth_header: String) -> Bool` — dev-open when `!auth_required()`; otherwise requires an exact
    `Authorization: Bearer <token>` match (inline compare, or `vault_cred.matches(...)` so the vault-held token is
    never revealed), failing closed on a missing, malformed or wrong header.
  - `principal` / a denial detail seam: the `BearerSource` the `http::Rest` exposure names as `principals:` and
    the mounted `ws::Hub` names for its upgrade. The transport's own refusal answers `401` for a bad bearer, so
    no hand-written admin handler produces an error body. Kept OUT of `edge_g`, so the
    `edge_never_touches_secrets` law stays certified.
- **`AdminRoles`** (a `std::api::RoleSource` — `fn holds(p: std::api::Principal, r: String) -> Bool`): the
  membership answer behind the declarative `requires: [admin]` rows. It holds `admin` for the operator principal
  (and dev-open when no operator token is configured); the anonymous `public` principal does not, so an
  anonymous caller is refused `403`. Named as `roles:` on the gateway's `http::Rest` and on the mounted
  `ws::Hub` — one role source for both transports.
- **`StaticUi`** (`ui_dir: String = ""`): `enabled()` (`len(self.ui_dir) > 0`), pure `safe_rel_path(req_path)`
  (rejects `..`, backslashes, NUL bytes and leading/double slashes; maps `/` -> `index.html`), `mime_for(path)`
  (`.html`/`.js`/`.css`/`.json`/`.svg`/`.png`/`.woff2`/`.ico`, fallback `application/octet-stream`), and
  `resolve_file(req_path) -> StaticAsset { ok, status, content_type, cache_control, body: Bytes }`:
  `/assets/*` -> `Cache-Control: public, max-age=31536000, immutable`, HTML -> `no-cache`, non-API/non-admin/
  non-asset SPA paths (`/buckets/*`) fall back to `index.html`, **`400`** on path traversal, **`404`** when
  `ui_dir` is unset or the asset is missing. Bodies are `Bytes`, so NUL-bearing assets survive.
- **`DepotMetrics`**: `render(st: proto::AdminStatusResp) -> String` builds the Prometheus text exposition
  (`std::metrics::Registry { namespace: "depot" }`) with `depot_buckets`, `depot_objects`, `depot_total_bytes`,
  `depot_tickets_minted`, `depot_commits_recorded`, `depot_auctions_run`, `depot_known_nodes` and the
  routing gauge `depot_routing_rules` (from `st.routing_rules`) — served as
  `text/plain; version=0.0.4; charset=utf-8`.
- Tests in `admin/tests/admin_test.hl`: bearer dev-open vs `401` (missing / wrong) when a token is set, `StaticUi`
  (`index.html`, `/assets/app.js` immutable header, binary `.woff2` with embedded NULs, SPA fallback
  `/buckets/123` -> `index.html`, `/../etc/passwd` -> `400`, missing asset -> `404`), and the Prometheus render
  including `depot_routing_rules`.

### 8. `gateway/` (Layer 2 — Binary #1: `main locus DepotGateway`, the control plane)
Imports `../proto`, `../policy`, `../catalog`, `../tickets`, `../router`, `../placement`, `../admin` — **ZERO
`../backends` import**. Wires `DEPOT_CATALOG_FILE` (default `/tmp/depot-catalog.json`), `DEPOT_NODE_ID` (default
`node-1`), `DEPOT_NODE_URL` (default `http://127.0.0.1:8096`), `DEPOT_NATS_URL`, `DEPOT_OPERATOR_TOKEN` (default
`""` = standalone dev mode) and `DEPOT_UI_DIR` (default `""` = static UI disabled); the operator token is never bound
as text or passed via CLI argv — `operator_credential()` selects `std::secret::Credential { env_var: "DEPOT_OPERATOR_TOKEN" }`
when set, else `std::secret::Credential { vault: std::env::var("HALE_SECRET_OPERATOR_TOKEN") }` into `OperatorBearer.vault_cred`.

- `DepotFallback` (`@bounded_by(req) fn handle(req) -> std::http::Response`) serves **only** the non-RPC edge
  routes and holds **zero** auth or secret handles (no `op_auth` param, no `unauthorized()` helper, no admin or
  SSE branch): `GET /healthz` -> `200 application/json {"ok":true,"service":"depot"}` (always open);
  `GET /metrics` -> Prometheus text from `DepotMetrics.render(self.router.admin_status_snapshot())`; and for any
  `GET` path that is not `/api/*` or `/admin/*`, the static SPA UI resolved by `StaticUi` — binary-safe
  (`send_fd` + `close_fd` with `takeover_raw: true`) so `.woff2`/`.png` assets keep their NUL bytes. `404`
  otherwise.
- **The admin plane is declarative:** `api DepotApi` carries three snapshot rows in addition to the `/api/*`
  rows — `rpc StorageRouter::admin_status_snapshot at "GET /admin/v1/status" requires: [admin]`,
  `rpc StorageRouter::list_nodes at "GET /admin/v1/nodes" requires: [admin]` and
  `rpc StorageRouter::recent_activity at "GET /admin/v1/activity" requires: [admin]` — plus the six routing-v1
  rows, each `requires: [admin]`: `GET /admin/v1/routes`, `POST /admin/v1/routes` (`status: 201`),
  `GET /admin/v1/routes/{id}`, `PATCH /admin/v1/routes/{id}`, `DELETE /admin/v1/routes/{id}` (`status: 204`)
  and `POST /admin/v1/routes/explain`. `StorageRouter` carries the read-only config params
  `auth_required: Bool = false` / `ui_enabled: Bool = false` so the status row reports the same booleans
  `/metrics` renders. The one live feed is the mounted `ws::Hub` at
  `/admin/v1/ws`, whose `bindings` row `proto::AdminActivity: self.hub requires: [admin], bound: 64,
  on_full: drop_old;` carries the same role gate. The redundant `/admin/v1/events` SSE endpoint (and
  `std::http::SseWriter` with it) is **removed**.
- `GatewayFront` — the gateway's whole edge surface in ONE child locus (`router`, `op_auth: OperatorBearer`,
  `grants: AdminRoles`, `ui: StaticUi`, `metrics: DepotMetrics`, `fallback: DepotFallback`, `hub: ws::Hub`,
  `web: api::Exposure`), exposed by a single
  `api::serve(router::DepotApi, http::Rest { bind: "127.0.0.1:8095", codec: json, principals: self.op_auth,
  roles: self.grants, anonymous: "public", fallback: self.fallback, hubs: [("/admin/v1/ws", self.hub)] },
  as: "web", receivers: { StorageRouter: self.router }, bound: 64, on_full: refuse)`. `anonymous: "public"`
  replaces the old `std::api::NoBearer` — the anonymous principal simply holds no `admin` role, which is what
  turns an anonymous admin call into a `403`.
- Local role-group bindings (`net_g` imported from `policy/law.hl`):
  `domain_g = { catalog::BucketCatalog, tickets::TicketSigner, router::StorageRouter, placement::Auctioneer,
  admin::OperatorBearer, admin::AdminRoles, admin::StaticUi, admin::DepotMetrics }`,
  `catalog_g = { catalog::BucketCatalog }`, `router_g = { router::StorageRouter }`,
  `edge_g = { admin::StaticUi }` (the static UI edge locus only — `OperatorBearer` and `AdminRoles` stay domain
  loci so `edge_never_touches_secrets` holds), `no_net_g = { catalog::BucketCatalog, tickets::TicketSigner }`.
- `main locus DepotGateway`:
  - **`claims { adopt DepotGatewayLaw; }`** — ZERO inline claims from `policy/law.hl`, plus the two
    gateway-local count claims `bid_requested_is_node_local` / `bid_offered_is_node_local`
    (`count subscribers(...) == 0` for the node-local auction handoff topics).
  - `params { front: GatewayFront = GatewayFront { }; hub: ws::Hub = ws::Hub { principals:
    self.op_auth, roles: ..., as: "hub" }; conn: nats::NatsConn { ... }; }` — the edge is one `GatewayFront`
    child locus; the pinned `NatsConn` carries the bound topics.
  - `bindings { proto::ObjectChanged: nats::NatsAdapter { }; proto::PlacementAward: nats::NatsAdapter { };
    proto::AdminActivity: self.hub requires: [admin], bound: 64, on_full: drop_old; }` — over NATS (no unix
    socket, no boot order); every bound topic carries an explicit bound, never a bare `@unbounded`.
  - `placement { front: cooperative(pool = edge) where async_io; conn: pinned; }` — ONE edge locus for the whole
    HTTP surface; the catalog loads lazily on its first public call (`ensure_loaded()`), so no blocking
    `std::io::fs::read_file` happens at birth.
- Must pass `hale check --matrix .`, `hale verify ./gateway` (**0 findings**), `hale build ./gateway`.

### 9. `node/` (Layer 2 — Binary #2: `main locus StorageNode`, replaces `replicator/`)
Imports `../proto`, `../policy`, `../backends`, `../tickets`, `../nodestore`.
Wires `DEPOT_NODE_PORT` (default `8096`), `DEPOT_NODE_ID`, `DEPOT_GATEWAY_URL` (default
`http://127.0.0.1:8095`), `DEPOT_LOCAL_ROOT` (default `/tmp/depot-local`), `DEPOT_MOUNT_DIR` (default
`/tmp/depot-mount`). The ticket HMAC key is NOT a param: `tickets::TicketSigner` reads
`DEPOT_TICKET_SECRET` directly through `std::secret::Signer`.

- Local role-group bindings (`net_g` imported from `policy/law.hl`):
  `domain_g = { nodestore::NodeEngine, nodestore::NodeHttp }`,
  `local_backends_g = { backends::LocalBackend, backends::MountBackend }`,
  `no_net_g = { backends::LocalBackend, backends::MountBackend }`, `edge_g = { } may_be_empty;`.
- `main locus StorageNode`:
  - **`claims { adopt DepotNodeLaw; }`** — ZERO inline claims; all laws come from `policy/law.hl`.
  - `params`: `port: Int = 8096`, `engine: nodestore::NodeEngine`, `http: nodestore::NodeHttp { engine: self.engine }`,
    `web: std::http::Server { port: self.port, handler: self.http }`.
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }` — the node is the SUBSCRIBER and
    creates the socket (the node starts FIRST).
  - **Placement note:** no explicit `placement` block and no manual `run()` loop. `std::http::Server`'s own
    `run()` never returns, so a second `run()` on the same cooperative pool would never start; a `where async_io`
    pool would forbid the blocking `std::io::fs` the storage drivers reach. On the default cooperative pool the
    bus subscriber's handler fires at the Server's sleep/yield drains, so the HTTP-visible engine IS the
    subscriber instance.
- Must pass `hale check --matrix .`, `hale verify ./node` (**0 findings**), `hale build ./node`.

### 10. `fleet/` (Layer 3 — `fleet locus DepotFleet`)
Imports `../gateway`, `../node`, `../proto`.
- `params { gw: gateway::DepotGateway; nd: node::StorageNode; }`
- `placement { gw: replicas(1); nd: replicas(2); }`
- `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
- `claims`:
  - `single_object_writer_across_fleet: count publishers(topic proto::ObjectChanged) == 1;`
  - `node_consumes_events: require subscribes(some nd, topic proto::ObjectChanged);`
- Must pass **`hale fleet check ./fleet`** with derived route `gw-0 -> nd-0, nd-1` (3 instances, 1 route).

---

## Run Order (any boot order — NATS, no unix socket)

Both binaries bind `proto::ObjectChanged` / `proto::PlacementAward` over NATS (`nats::NatsAdapter`), so there is
no unix socket and no required boot order: start a broker, then the gateway and any number of nodes in whatever
order suits you. The gateway additionally takes `DEPOT_OPERATOR_TOKEN` (or the Habitat vault slot
`HALE_SECRET_OPERATOR_TOKEN`) for the admin plane and `DEPOT_UI_DIR` for the static SPA UI.

```sh
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

DEPOT_TICKET_SECRET=... DEPOT_NATS_URL=nats://127.0.0.1:4222 \
  DEPOT_CATALOG_FILE=/tmp/depot-catalog.json DEPOT_NODE_URL=http://127.0.0.1:8096 \
  DEPOT_NODE_ID=node-1 DEPOT_OPERATOR_TOKEN=... DEPOT_UI_DIR=/path/to/ui/dist \
  ./gateway/gateway &

DEPOT_TICKET_SECRET=... DEPOT_NATS_URL=nats://127.0.0.1:4222 \
  DEPOT_LOCAL_ROOT=/tmp/depot-local DEPOT_MOUNT_DIR=/tmp/depot-mount \
  DEPOT_GATEWAY_URL=http://127.0.0.1:8095 DEPOT_NODE_ID=node-1 ./node/node &
```

`sh smoke_e2e.sh` runs the live end-to-end suite (every assertion passed, **0 failed**) against the real
binaries and an ephemeral NATS broker: health & stats on `:8095`, `:8096` and `:8097`; bucket CRUD;
`POST /api/uploads` -> direct raw `PUT` to the winning node's `upload_url` -> catalog lists the object; upload
replay `410`, tampered sig/params `403`, wrong size/sha256 `400`, pre-upload quota `422`, duplicate
`idempotency_key` `409`; `GET /api/objects/{bucket}/{key}` -> direct `GET` on `download_url` -> exact bytes +
`ETag`; download replay `410`; Mount round-trip then removing `.depot-mounted` -> `503 BackendDown` without
corrupting the catalog; `DELETE` `204` -> async blob removal on `$LOCAL_ROOT` with `/node/stats`
`delete_events >= 1`; gateway restart reloading the catalog with fresh working download URLs; the placement auction
contract (mount routing, headroom routing, hold release, failover to `node-1`); and the admin-plane
contract (the declarative `requires: [admin]` rows `/admin/v1/status`, `/admin/v1/nodes`, `/admin/v1/activity`
answering `403` anonymously, `401` to a wrong bearer and `200` to the operator bearer; the mounted `ws::Hub` at
`/admin/v1/ws` as the one live feed; unauthenticated Prometheus `/metrics`; and the single-origin static SPA UI:
`/` and SPA fallback as `text/html` `no-cache`, `/assets/*` immutable and byte-exact including embedded NULs,
`404` on a missing asset, `400` on path traversal).

The routing-v1 section of the same suite drives the six `/admin/v1/routes*` rows through the declarative
`requires: [admin]` gate (`403` anonymous, `401` bad bearer, `200`/`201`/`204` operator bearer), the CRUD
lifecycle (create, list sorted by priority, get, patch, `409` duplicate, `422` invalid `min_size > max_size`,
delete), the `POST /admin/v1/routes/explain` dry run (predicate matching, priority tie-break, disabled rule
skipped, bucket fallback), and the live cutover: bucket defaults to `local`, object A lands on `local`, an admin
rule routing `payload_kind: "backup"` to `mount` (plus a rule pinning `node-1` / `node-2`) routes object B —
uploaded without a client-named backend — to `mount` with `matched_rule_id` and a `routed_by` / `payload_kind`
stamped `ObjectMeta`; multipart honors the same rule; and **both** object A (on `local`) and object B (on
`mount`) download with exact SHA-256 and bytes after the rule changed. The live WS `AdminActivity` publishes
`route_created` / `route_patched` / `route_deleted`, and `/metrics` exposes `depot_routing_rules`.

The checked-in operator console (`ui/`) is a zero-build, CSP-safe ES module (every node built with
`createElement` + `textContent`, zero `innerHTML`, zero inline `<script>` or handler attributes) with five
views: overview (KPIs incl. `routes`, live WS badge and activity stream), buckets & objects (bucket CRUD,
quota gauges, object browser showing `backend` / `routed by` / `payload kind`, presigned upload with an
optional semantic `payload kind`, download, delete), **routing** (active rule table with toggle/edit/delete,
new-rule form, Explain dry-run panel), nodes (roster + live `/node/stats` probe) and activity (replay + live
stream with a kind filter carrying `route_created` / `route_patched` / `route_deleted`).

---

## Verification Gates (All Must Pass)

1. `hale check --matrix .`
2. `hale check --units ./proto`
3. Run `hale test` per seed (8-seed matrix): `hale test ./proto && hale test ./tickets && hale test ./catalog && hale test ./backends && hale test ./placement && hale test ./router && hale test ./nodestore && hale test ./admin`
4. `hale verify ./gateway` and `hale verify ./node` (`0 findings` on both)
5. `hale fleet check ./fleet`
6. `hale fmt --check` on all `.hl` files
7. `hale build ./gateway && hale build ./node && sh smoke_e2e.sh`
8. `sh handbook/verify_handbook.sh`
9. Clean logical commits on a feature branch before fast-forward merge to `main`
