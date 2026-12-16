# `depot` v2 — Control-Plane Gateway + Storage Node in Hale 0.45 (`Local` + `Mount` + `Object`)

**Goal:** Build **Depot**, an idiomatic multi-seed + multi-binary Hale 0.45 object storage system that splits the
**control plane** (`gateway/`) from per-host **storage capacity** (`node/`, absorbing the former `replicator/`)
using **one-time HMAC-signed presigned transfer URLs** that clients redeem directly against storage nodes.

**Preserved across the split:**
- Compile-time strong unit types (`ByteCount`, `ItemCount`, `PriorityLevel`, `Duration`, `Time`)
- Open vendor-neutral `@wire_case(snake) BackendKind = enum { Local, Mount, Object, Other(String) \`json:",other"\`, }`
- Shared constitution in `policy/law.hl` + `hale.toml` `--matrix`
- `handbook/` untouched (`sh handbook/verify_handbook.sh` stays green)

> **Single Source of Truth for Architectural Laws:** Do NOT copy architectural claims into prose or inline binary
> blocks — every law is declared once in [`policy/law.hl`](./policy/law.hl) (`hale doc ./policy`) and enforced
> across every binary entrypoint via [`hale.toml`](./hale.toml) (`hale check --matrix .`).
> **Handbook:** every engineer on this repo has the **Hale Agent Handbook (v3.2)** in `handbook/`
> (`handbook/HANDBOOK.md`, `handbook/topics/*.md`, `handbook/recipes/`). Read ONLY the relevant handbook nodes and
> use **`Toolchain::doc`** for exact stdlib signatures. Always use **`Toolchain::check`**, **`Toolchain::verify`**,
> **`Toolchain::test`**, **`Toolchain::build`**, and **`Toolchain::fmt`**.

---

## Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto):  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                       `PriorityLevel`), `@wire_case` enums, `x?: T`, presigned ticket
                                       wire records, `topic ObjectChanged`, SHA-256 + canonical payloads
                         policy/       Shared constitutions (`DepotBase extends std::law::Standard`
                                       -> `DepotGatewayLaw`, `DepotNodeLaw`) + `net_g`
Layer 1 (domain Σ):      tickets/      @sealed TicketSigner (HMAC-SHA256 via std::secret::Signer),
                                       @sealed TicketGate (signer + single-use UsedTickets LRU),
                                       RFC 3986 upload/download URL builders, commit receipts
                         catalog/      @sealed BucketCatalog (@form(hashmap), @form(vec) journal,
                                       `ByteCount` conservation closure, atomic save)
                         backends/     @sealed LocalBackend, @sealed MountBackend (sentinel + same-mount
                                       `.staging/`), @sealed ObjectBackend (AWS SigV4 + std::secret::Credential);
                                       string AND binary (`put_bytes`/`get_bytes`) I/O
                         router/       @sealed StorageRouter (@form(lru_cache) meta + idempotency caches,
                                       quota gate BEFORE minting, on_failure restart, bus publisher,
                                       `api DepotApi`) — imports ONLY proto/catalog/tickets (no drivers!)
                         nodestore/    @sealed NodeEngine (three drivers, TicketGate, AuditRing ring buffer,
                                       ReplicationQueue heap, ObjectChanged subscriber) + @sealed NodeHttp
                                       (`std::http::Handler`: /healthz, /node/stats, /u/:ticket_id, /d/:ticket_id)
Layer 2 (binaries ⊥):    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest +
                                       fallback:, unix bus publisher, 127.0.0.1:8095)
                         node/         main locus StorageNode (`adopt DepotNodeLaw`, std::http::Server with
                                       NodeHttp on 127.0.0.1:8096, unix bus subscriber — the node starts first)
Layer 3 (Multi-Σ):       fleet/        fleet locus DepotFleet (1× gateway + 2× node over unix route,
                                       verified by `hale fleet check ./fleet`)
```

**Removed:** `replicator/` — its event-audit and replication-queue duties now live in `nodestore/`'s
`NodeEngine` inside the storage node, and `DepotReplicatorLaw` is replaced by `DepotNodeLaw`.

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
  `backend`, **`node_id: String = "node-1"`** (the storage node holding the blob), `created_at`, `updated_at`.
- `ObjectKeyReq`: `bucket`, `key`.
- `UploadTicketReq`: `bucket`, `key`, `size: ByteCount`, `sha256`, `content_type = "application/octet-stream"`,
  `idempotency_key?`.
- `UploadTicketResp`: `ticket_id`, `method` (`"PUT"`), `upload_url`, `node_id`, `backend`, `expires_at: Time`.
- `CommitNotice`: `ticket_id`, `bucket`, `key`, `size`, `sha256`, `content_type`, `backend`, `node_id`,
  `exp_unix: Int`, `sig: String` (the node's HMAC receipt back to the gateway).
- `DownloadTicketResp`: `meta: ObjectMeta`, `method` (`"GET"`), `download_url`, `ticket_id`, `node_id`,
  `expires_at: Time`.
- `NodeStats`: `node_id`, `local_ok`, `mount_ok`, `object_configured`, `total_events`, `put_events`,
  `delete_events`, `queued_jobs`, `used_tickets`, `uploads_completed`, `downloads_completed`.
- `BucketList`: `total`, `buckets: bounded[BucketConfig; 64]`.
- `ObjectList`: `bucket`, `total`, `objects: bounded[ObjectMeta; 256]`.
- `DepotStats` (pure control plane): `buckets`, `objects`, `total_bytes`, `default_node_id`, `default_node_url`,
  `tickets_minted`, `commits_recorded`.
- `Empty { }`
- `DepotError`: `@not_found NotFound(String)`, `@conflict Conflict(String)`, `Invalid(String)`,
  `QuotaExceeded(String)`, `BackendDown(String)`, `Internal(String)`.
- `ObjectEvent`: `bucket`, `key`, `kind` (`"put" | "deleted"`), `backend`, `size`, `sha256`, `priority = 5`,
  `target_delay = 5s`.
- `topic ObjectChanged { payload: ObjectEvent; subject: "depot.object.changed"; }`
- **Pure helpers in `proto/`:** `validate_bucket_name(s)` (lowercase ASCII `[a-z0-9-]`, 2..48 chars),
  `validate_object_key(k)` (1..256 codepoints, rejects leading `/`, `..`, backslash — blocks path traversal),
  `object_id(bucket, key) -> String`, `sha256_hex(data: String) -> String`,
  `sha256_bytes_hex(data: Bytes) -> String` (binary-safe), `validate_sha256_hex(s) -> Bool` (64 lowercase hex),
  `url_encode_query(s) -> String` (RFC 3986 query encoding, `/` -> `%2F`), and the shared canonical signing
  payloads `canonical_upload_payload`, `canonical_download_payload`, `canonical_commit_payload` (one
  newline-joined form per ticket kind; gateway mints and node verifies from the same builder).
- Tests in `proto/tests/proto_test.hl`: bucket/key validation (rejects `../etc/passwd`, `/abs`, empty),
  `sha256_hex` known vectors, `sha256_bytes_hex`, `validate_sha256_hex`, `url_encode_query` (`/` -> `%2F`,
  space -> `%20`, `+` -> `%2B`), `@wire_case` enum `parse`/`name`, `PatchBucket` `api_decode`, canonical payloads.

### 2. `policy/` (Layer 0 — Shared Constitution; imports ONLY `../proto`)
- `group net_g = { std::http::* };` — the HTTP surface (`request`/`get`/`post`/`Client` plus the inbound server
  plumbing an `api::serve` exposure reaches). Claims quantify a `domain_g` (never `program`) against it, so the
  exposure itself is exempt while the control-plane domain loci are proven to dial nothing.
- `constitution DepotBase extends std::law::Standard`:
  - `domain_is_sealed: require sealed(all domain_g);`
  - `edge_never_touches_secrets: forbid reaches(edge_g, effects(secret_use));`
  - `isolated_never_dials_http: forbid reaches(no_net_g, net_g);`
- `constitution DepotGatewayLaw extends DepotBase` (the control-plane `gateway/` binary):
  - `edge_never_bypasses_router_to_catalog: forbid reaches(edge_g, catalog_g) avoiding router_g;`
  - `gateway_domain_never_dials_http: forbid reaches(domain_g, net_g);` — control-plane domain loci (catalog,
    ticket signer, router) make **ZERO outbound HTTP calls**; clients talk directly to storage nodes through the
    presigned transfer URLs the gateway mints. (`program` is NOT quantified against `std::http::*` because
    `http::Rest` itself lives in `std::http::*`.)
  - `one_object_event_publisher: count publishers(topic proto::ObjectChanged) == 1;`
- `constitution DepotNodeLaw extends DepotBase` (the storage `node/` binary; replaces `DepotReplicatorLaw`):
  - `node_listens: require subscribes(some domain_g, topic proto::ObjectChanged);`
  - `local_drivers_never_touch_secrets: forbid reaches(local_backends_g, effects(secret_use));`
  - `node_never_publishes_events: count publishers(topic proto::ObjectChanged) == 0;`
- **`hale.toml`**: `[environments.depot] constitution = "DepotBase"`,
  `entrypoints = ["gateway", "node"]` (the former `"replicator"` entrypoint is gone); `[fleets] local = "fleet"`.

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
  - Atomic JSON persistence (`mkdir_all` + `.tmp` + `rename`) loaded in `birth()`.
  - Methods: `create_bucket`, `patch_bucket` (rejects shrinking `max_bytes` below `used_bytes` with `Conflict`),
    `get_bucket`, `list_buckets`, `delete_bucket` (rejects non-empty bucket with `Conflict`),
    `check_quota(bucket, key, new_size)` (accounts for overwriting an existing key), `record_put(meta)`,
    `get_object`, `list_objects`, `record_delete`, `stats()` -> `CatalogCounts` (buckets/objects/total_bytes),
    `object_count()`.
- Tests in `catalog/tests/catalog_test.hl`: bucket CRUD, `PatchBucket` optional fields, quota enforcement +
  overwrite delta math, non-empty bucket delete rejection, persistence reload with `dissolve()` temp cleanup.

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

### 6. `router/` (Layer 1 — `@sealed` Control-Plane Policy Router + `api DepotApi`)
Imports ONLY `../proto`, `../catalog`, `../tickets` — **no `../backends` import, no storage drivers**.

- `@form(lru_cache, cap = 256)` `MetaCache` (`proto::ObjectMeta indexed_by id`) and `IdemCache`
  (`SeenPut { idempotency_key, object_id } indexed_by idempotency_key`).
- `@sealed locus StorageRouter`:
  - Owns `catalog: catalog::BucketCatalog`, `signer: tickets::TicketSigner`, `meta_cache`, `idem`,
    `node_id = "node-1"`, `node_url = "http://127.0.0.1:8096"`, `ticket_ttl: Duration = 300s`, counters
    (`tickets_minted`, `commits_recorded`, `cache_hits`, `cache_misses`, `seq`).
  - `bus { publish proto::ObjectChanged; }` — the ONE publisher fleet-wide.
  - `on_failure(c: catalog::BucketCatalog, err: ClosureViolation) { restart(c) for 3; }`
  - `backend_routable(kind)` — exhaustive `match` on `BackendKind` (`.Other(name)` -> `BackendDown`), no wildcard.
  - **`POST /api/uploads`** (`request_upload`, `status: 201`) -> `UploadTicketResp`: validates bucket/key/
    sha256/size, rejects duplicate `idempotency_key` (`409 Conflict`), looks up the bucket (`404`), rejects
    `.Other(name)` (`BackendDown`), gates `catalog.check_quota` **BEFORE** minting (`422 QuotaExceeded`), records
    the idempotency key, mints a one-time signed `PUT` URL to `node_url`.
  - **`POST /api/commits`** (`commit_upload`, `200`) -> `ObjectMeta`: verifies the node's HMAC receipt via
    `TicketSigner::verify_commit` + expiry, re-checks quota, calls `catalog.record_put(meta)`, updates
    `MetaCache`, publishes `proto::ObjectChanged` (`kind: "put"`), returns `ObjectMeta`.
  - **`GET /api/objects/{bucket}/{key}`** (`get_object`, `200`) -> `DownloadTicketResp`: read-through
    `MetaCache`, mints a one-time signed `GET` URL to the holding node (`meta.node_id`).
  - **`DELETE /api/objects/{bucket}/{key}`** (`delete_object`, `status: 204`) -> `Empty`: removes from the
    catalog, evicts `MetaCache`, publishes `proto::ObjectChanged` (`kind: "deleted"`). Metadata only — the node
    purges the blob from its bus subscription.
  - Bucket control plane: `GET /api/stats` (`DepotStats`), `GET /api/buckets`, `POST /api/buckets` (`201`),
    `GET /api/buckets/{name}`, `PATCH /api/buckets/{name}`, `DELETE /api/buckets/{name}` (`204`),
    `GET /api/buckets/{name}/objects`.
  - Test seams: `cache_hit_count`, `cache_miss_count`, `idem_len`, `tickets_minted_count`,
    `commits_recorded_count`.
- `api DepotApi` (11 routes, served by the gateway over `http::Rest`):
  `GET /api/stats`, `GET /api/buckets`, `POST /api/buckets` (201), `GET /api/buckets/{name}`,
  `PATCH /api/buckets/{name}`, `DELETE /api/buckets/{name}` (204), `GET /api/buckets/{name}/objects`,
  `POST /api/uploads` (201), `POST /api/commits`, `GET /api/objects/{bucket}/{key}`,
  `DELETE /api/objects/{bucket}/{key}` (204).
- Tests in `router/tests/router_test.hl`: upload ticket minting (quota gate before mint, duplicate idempotency
  409, `.Other(name)` BackendDown), commit receipt verification + `ObjectChanged` "put", download ticket minting
  with MetaCache read-through, delete + `ObjectChanged` "deleted", cache hit/miss counters, 404s.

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

### 8. `gateway/` (Layer 2 — Binary #1: `main locus DepotGateway`, the control plane)
Imports `../proto`, `../policy`, `../catalog`, `../tickets`, `../router` — **ZERO `../backends` import**.
Wires `DEPOT_CATALOG_FILE` (default `/tmp/depot-catalog.json`), `DEPOT_NODE_ID` (default `node-1`),
`DEPOT_NODE_URL` (default `http://127.0.0.1:8096`).

- `DepotFallback` (`@unbounded fn handle(req) -> std::http::Response`): `GET /healthz` ->
  `200 application/json {"ok":true,"service":"depot"}`; `GET /` -> compact HTML index documenting the split API
  surface (bucket CRUD, `POST /api/uploads`, `POST /api/commits`, `GET /api/objects/{bucket}/{key}` download
  tickets, `DELETE /api/objects/{bucket}/{key}`); `404` otherwise.
- Local role-group bindings (`net_g` imported from `policy/law.hl`):
  `domain_g = { catalog::BucketCatalog, tickets::TicketSigner, router::StorageRouter }`,
  `catalog_g = { catalog::BucketCatalog }`, `router_g = { router::StorageRouter }`,
  `edge_g = { DepotFallback }`, `no_net_g = { catalog::BucketCatalog, tickets::TicketSigner }`.
- `main locus DepotGateway`:
  - **`claims { adopt DepotGatewayLaw; }`** — ZERO inline claims; all laws come from `policy/law.hl`.
  - Serves `router::DepotApi` over `http::Rest` (`bind: "127.0.0.1:8095"`, `codec: json`,
    `anonymous: "public"`, `fallback: self.front`, `receivers: { StorageRouter: self.router }`, `bound: 64`,
    `on_full: refuse`).
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }` (the ONE publisher; attaches after the
    node creates the socket).
  - `placement`: `router: cooperative(pool = work);` (plain pool — NO `where async_io`, it touches blocking
    `std::io::fs` for catalog persistence), `web` and `front`: `cooperative(pool = edge) where async_io;`.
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

## Run Order (node first!)

The storage node is the `proto::ObjectChanged` subscriber and creates `/tmp/depot-events.sock`; the gateway is
the one publisher and attaches second (a declared binding the broker cannot honor fails birth). Always remove a
stale socket first, then start the node, wait for the socket, then start the gateway:

```sh
rm -f /tmp/depot-events.sock
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

DEPOT_TICKET_SECRET=... DEPOT_LOCAL_ROOT=/tmp/depot-local DEPOT_MOUNT_DIR=/tmp/depot-mount \
  DEPOT_GATEWAY_URL=http://127.0.0.1:8095 DEPOT_NODE_ID=node-1 ./node/node &
until [ -S /tmp/depot-events.sock ]; do sleep 0.1; done

DEPOT_TICKET_SECRET=... DEPOT_CATALOG_FILE=/tmp/depot-catalog.json \
  DEPOT_NODE_URL=http://127.0.0.1:8096 DEPOT_NODE_ID=node-1 ./gateway/gateway &
```

`sh smoke_e2e.sh` runs the live end-to-end suite (145 assertions) against both real binaries: health & stats on
`:8095` and `:8096`, bucket CRUD, `POST /api/uploads` -> direct raw `PUT` to the node's `upload_url` -> catalog
lists the object, upload replay `410`, tampered sig/params `403`, wrong size/sha256 `400`, pre-upload quota
`422`, duplicate `idempotency_key` `409`, `GET /api/objects/{bucket}/{key}` -> direct `GET` on `download_url`
-> exact bytes + `ETag`, download replay `410`, Mount round-trip then removing `.depot-mounted` -> `503
BackendDown` without corrupting the catalog, `DELETE` `204` -> async blob removal on `$LOCAL_ROOT` with
`/node/stats` `delete_events >= 1`, and gateway restart reloading the catalog with fresh working download URLs.

---

## Verification Gates (All Must Pass)

1. `hale check --matrix .`
2. `hale check --units ./proto`
3. Run `hale test` per seed: `hale test ./proto && hale test ./tickets && hale test ./catalog && hale test ./backends && hale test ./router && hale test ./nodestore`
4. `hale verify ./gateway` and `hale verify ./node` (`0 findings` on both)
5. `hale fleet check ./fleet`
6. `hale fmt --check` on all `.hl` files
7. `hale build ./gateway && hale build ./node && sh smoke_e2e.sh`
8. `sh handbook/verify_handbook.sh`
9. Clean logical commits on branch `arch/control-data-split`
