# `depot` — Unified Object Storage Gateway in Hale 0.45 (`Local` + `Mount` + `Object`)

**Goal:** Build **Depot**, a real, idiomatic multi-seed + multi-binary Hale 0.45 object storage gateway that unifies **local drives (`Local`)**, **mounted shares (`Mount`)**, and **cloud object stores (`Object`)** behind one canonical systems API and policy router — with compile-time unit types (`ByteCount`, `ItemCount`, `PriorityLevel`, `Duration`) and a **single shared constitution** (`policy/law.hl` + `hale.toml` `--matrix`).

> **Single Source of Truth for Architectural Laws:** Do NOT copy architectural claims into prose or inline binary blocks — every law is declared once in [`policy/law.hl`](./policy/law.hl) (`hale doc ./policy`) and enforced across every binary entrypoint via [`hale.toml`](./hale.toml) (`hale check --matrix .`).
> **Handbook:** Every engineer on this repo has the **Hale Agent Handbook (v3.1)** in `handbook/` (`handbook/HANDBOOK.md`, `handbook/topics/*.md`, `handbook/recipes/`). Read ONLY the relevant handbook nodes and use **`Toolchain::doc`** for exact stdlib signatures. Always use **`Toolchain::check`**, **`Toolchain::verify`**, **`Toolchain::test`**, **`Toolchain::build`**, and **`Toolchain::fmt`**.

---

## Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto):  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`, `PriorityLevel`), `@wire_case` enums, `x?: T`, `topic ObjectChanged`
                         policy/       Shared constitutions (`DepotBase extends std::law::Standard` -> `DepotGatewayLaw`, `DepotReplicatorLaw`) + `net_g`
Layer 1 (domain Σ):      catalog/      @sealed BucketCatalog (@form(hashmap), @form(vec) journal, `ByteCount` conservation closure, atomic save)
                         backends/     @sealed LocalBackend, @sealed MountBackend (mount sentinel + same-mount .tmp), @sealed ObjectBackend (SigV4 + std::secret::Credential)
                         router/       @sealed StorageRouter (@form(lru_cache), policy routing, quota gate, bus publisher, api DepotApi)
Layer 2 (binaries ⊥):    gateway/      main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest + fallback:, unix bus binding)
                         replicator/   main locus ReplicatorWorker (`adopt DepotReplicatorLaw`, @form(heap) `Duration` queue, @form(ring_buffer) audit trail, unix bus binding)
Layer 3 (Multi-Σ):       fleet/        fleet locus DepotFleet (composes gateway + replicator over unix route, verified by `hale fleet check ./fleet`)
```

---

## Seed-by-Seed Specification

### 1. `proto/` (Layer 0 — PURE `Σ-proto` ONLY! NO publishing loci!)
Keep `proto/` free of publishing loci so subscriber binaries (`replicator/`) importing `proto/` never pull publisher declarations into their fleet topology!
- **Compile-time units & bounded types (no raw `Int` for domain quantities/counts/priorities):**
  - `unit B; unit KiB = 1024 B; unit MiB = 1024 KiB; unit GiB = 1024 MiB; type ByteCount = quantity Int in B;` (`0KiB` for zero bytes; `100MiB` default quota).
  - `type ItemCount = Int { range: 0..1_000_000_000; }` (`fits in: u32`).
  - `type PriorityLevel = Int { range: 1..=10; }` (`fits in: u8`, validated automatically on JSON decode).
- `BackendKind`: `@wire_case(snake) type BackendKind = enum { Local, Mount, Object, Other(String) `json:",other"`, };` — wire values `"local"` / `"mount"` / `"object"`; an unknown backend name (e.g. `"azureblob"`) decodes to `Other(name)` and re-encodes to the identical wire string (forward-compatible).
- `StorageClass`: `@wire_case(snake) type StorageClass = enum { Hot, Warm, Cold };`
- `BucketConfig`: `name: String`, `storage_class: StorageClass = StorageClass::Hot`, `backend: BackendKind = BackendKind::Local`, `max_bytes: ByteCount = 100MiB`, `used_bytes: ByteCount = 0KiB`, `object_count: ItemCount = 0`, `created_at: Time`, `updated_at: Time`.
- `CreateBucket`: `name: String`, `storage_class: StorageClass = StorageClass::Hot`, `backend: BackendKind = BackendKind::Local`, `max_bytes: ByteCount = 100MiB`.
- `PatchBucket`: `name: String`, `storage_class?: StorageClass`, `backend?: BackendKind`, `max_bytes?: ByteCount`.
- `BucketKey`: `name: String`.
- `ObjectMeta`: `id: String` (canonical `"<bucket>/<key>"`), `bucket: String`, `key: String`, `size: ByteCount`, `sha256: String`, `content_type: String`, `backend: BackendKind`, `created_at: Time`, `updated_at: Time`.
- `PutObjectReq`: `bucket: String`, `key: String`, `content_type: String = "application/octet-stream"`, `body: String`, `idempotency_key?: String`.
- `ObjectKeyReq`: `bucket: String`, `key: String`.
- `ObjectResp`: `meta: ObjectMeta`, `body: String`.
- `BucketList`: `total: ItemCount`, `buckets: bounded[BucketConfig; 64]`.
- `ObjectList`: `bucket: String`, `total: ItemCount`, `objects: bounded[ObjectMeta; 256]`.
- `DepotStats`: `buckets: ItemCount`, `objects: ItemCount`, `total_bytes: ByteCount`, `local_ok: Bool`, `mount_ok: Bool`, `object_configured: Bool`.
- `Empty { }`
- `DepotError`: `@not_found NotFound(String)`, `@conflict Conflict(String)`, `Invalid(String)`, `QuotaExceeded(String)`, `BackendDown(String)`, `Internal(String)`.
- `ObjectEvent`: `bucket: String`, `key: String`, `kind: String` (`"put" | "deleted"`), `backend: BackendKind`, `size: ByteCount`, `sha256: String`, `priority: PriorityLevel = 5`, `target_delay: Duration = 5s`.
- `topic ObjectChanged { payload: ObjectEvent; subject: "depot.object.changed"; }`
- **Shared policy seed (`policy/law.hl`):** imports ONLY `../proto` and owns the entire constitution hierarchy (`DepotBase extends std::law::Standard` → `DepotGatewayLaw`, `DepotReplicatorLaw`) + shared `net_g`. Enforced across every binary via `hale.toml` + `hale check --matrix .`.
- Pure validation helpers in `proto/`: `validate_bucket_name(s)` (lowercase ASCII `[a-z0-9-]`, 2..48 chars), `validate_object_key(k)` (1..256 codepoints, rejects leading `/`, `..`, `\0`, `\` to block path traversal!), `object_id(bucket, key) -> String`, `sha256_hex(data: String) -> String`.
- Tests in `proto/tests/proto_test.hl`: verify bucket/key validation (rejects `../etc/passwd`, `/abs`, empty), `sha256_hex` known SHA-256 vector (`""` -> `"e3b0c442..."`, `"hello"` -> `"2cf24dba..."`), `@wire_case` enum `parse`/`name`, `PatchBucket` `api_decode`.

### 2. `catalog/` (Layer 1 — `@sealed` Metadata, Quotas & Journal)
Imports `../proto` as `proto`. Must NEVER touch `std::http::*` or `std::secret::*`.
- `@form(hashmap)` `BucketTable` (`pool entries of proto::BucketConfig indexed_by name;`).
- `@form(hashmap)` `ObjectTable` (`pool entries of proto::ObjectMeta indexed_by id;`).
- `@form(vec)` `CatalogJournal` (`heap items of JournalEntry;`) recording every catalog mutation (`kind`, `target`, `delta_bytes`, `at: Time`).
- `@sealed locus BucketCatalog`:
  - `params`: `data_file: String = ""`, `total_used: Int = 0`, `total_limit: Int = 0`, `buckets: BucketTable`, `objects: ObjectTable`, `journal: CatalogJournal`.
  - `closure quota_non_negative`: `self.total_used ~~ self.total_used within 0;` or non-negative invariant checked on `epoch tick` (or `self.debits ~~ self.credits within 0;` tracking exact `bytes_added` / `bytes_removed + total_used` conservation!).
  - Atomic JSON persistence (`mkdir_all` + `.tmp` + `rename`) loaded in `birth()`.
  - Methods: `create_bucket`, `patch_bucket` (rejects shrinking `max_bytes` below current `used_bytes` with `Conflict`), `get_bucket`, `list_buckets`, `delete_bucket` (rejects non-empty bucket with `Conflict`), `check_quota(bucket, key, new_size)` (accounts for overwriting existing key!), `record_put(meta)`, `get_object(bucket, key)`, `list_objects(bucket)`, `record_delete(bucket, key)`, `stats()`.
- Tests in `catalog/tests/catalog_test.hl`: bucket CRUD, `PatchBucket` optional fields, quota enforcement + overwrite delta math, non-empty bucket delete rejection, persistence reload with `dissolve()` temp cleanup.

### 3. `backends/` (Layer 1 — `@sealed` Storage Drivers: `Local`, `Mount`, `Object`)
Imports `../proto` as `proto`.
- **`@sealed locus LocalBackend`:**
  - `params`: `root_dir: String = "/tmp/depot-local"`.
  - `kind() -> proto::BackendKind` returns `BackendKind::Local`.
  - Stores object payloads cleanly under `<root_dir>/<bucket>/<safe_key_path>` with `mkdir_all`, writes `.tmp` + atomic `rename`, computes/verifies `proto::sha256_hex`, rejects any invalid bucket/key via `proto::validate_*`.
  - Methods: `healthy() -> Bool`, `put(bucket, key, data) -> String fallible(proto::DepotError)` (returns `sha256`), `get(bucket, key) -> String fallible(proto::DepotError)`, `head_size(bucket, key) -> Int fallible(proto::DepotError)`, `remove(bucket, key) fallible(proto::DepotError)`.
- **`@sealed locus MountBackend`:**
  - `params`: `mount_dir: String = ""`, `sentinel_file: String = ".depot-mounted"`.
  - `kind() -> proto::BackendKind` returns `BackendKind::Mount`.
  - **Mount-liveness protection:** `healthy()` checks `len(self.mount_dir) > 0 && std::io::fs::file_exists(self.mount_dir + "/" + self.sentinel_file)`. If unmounted/missing sentinel, EVERY `put`/`get`/`remove` immediately fails with **`proto::DepotError::BackendDown("mount unavailable")`** — NEVER silently writing onto the local root disk!
  - **Same-mount atomic staging:** Writes `<mount_dir>/.staging/<pid>-<seq>.tmp` inside `mount_dir` and `rename`s to `<mount_dir>/<bucket>/<key>` so renames never fail with `EXDEV` across filesystems!
- **`@sealed locus ObjectBackend`:**
  - `params`: `endpoint: String = ""`, `region: String = "us-east-1"`, `access_key_id: String = ""`, `secret: std::secret::Credential = std::secret::Credential { vault: "depot-object-secret" }`.
  - `kind() -> proto::BackendKind` returns `BackendKind::Object`; `configured() -> Bool` (`len(self.endpoint) > 0 && len(self.access_key_id) > 0`).
  - Pure helper **`sigv4_auth_header(method, host, path, query, payload_sha256, amz_date, date_stamp, region, access_key, secret_key) -> String`** implementing real AWS Signature Version 4 using `std::crypto::hmac_sha256`, `std::crypto::sha256`, and `std::hex::encode`! The signing surface is gated on `proto::BackendKind::Object` (a non-object kind fails `Invalid` and never touches the secret), so no signing logic lives in `LocalBackend`/`MountBackend` and none leaks to callers.
  - `put`, `get`, `remove` methods: return `BackendDown("object backend not configured")` if `!self.configured()`, otherwise build the SigV4-signed `std::http::ClientRequest` (consuming `self.secret.reveal_text()` under Hale's single-statement wire rule or inside a `@secret` parameter!) and call `std::http::request(...)`.
- Tests in `backends/tests/backends_test.hl`:
  - Real `LocalBackend` put/get/head/delete + SHA-256 verification + traversal rejection + temp cleanup in `dissolve()`.
  - Real `MountBackend` testing BOTH **unmounted (missing sentinel) → `BackendDown`** AND **mounted (sentinel present) → atomic put/get/delete**!
  - Real `ObjectBackend` SigV4 signing vector test (verifying exact `AWS4-HMAC-SHA256 Credential=... SignedHeaders=... Signature=<64-hex-chars>` format & determinism!) + unconfigured `BackendDown` check.

### 4. `router/` (Layer 1 — `@sealed` Policy Router, Quota Gate, LRU Cache & `api DepotApi`)
Imports `../proto`, `../catalog`, `../backends`.
- `@form(lru_cache, cap = 256)` `MetaCache` (`pool entries of proto::ObjectMeta indexed_by id;`) and `@form(lru_cache, cap = 256)` `IdemCache` for idempotency keys.
- `@sealed locus StorageRouter`:
  - Owns `catalog: catalog::BucketCatalog`, `local: backends::LocalBackend`, `mount: backends::MountBackend`, `object: backends::ObjectBackend`, `meta_cache: MetaCache`, `idem: IdemCache`. Dispatch matches `proto::BackendKind` EXHAUSTIVELY (`.Local` → `LocalBackend`, `.Mount` → `MountBackend`, `.Object` → `ObjectBackend`, `.Other(name)` → `BackendDown` surfacing the unknown name) — no wildcard arm.
  - `bus { publish proto::ObjectChanged; }`
  - `on_failure(c: catalog::BucketCatalog, err: ClosureViolation) { restart(c) for 3; }`
  - Policy routing: resolves target backend from bucket's `backend` (and `storage_class`), checks quota via `catalog` BEFORE writing backend, verifies SHA-256 on read, invalidates/populates `MetaCache`, publishes `proto::ObjectChanged` laterally on every `put`/`delete`.
  - Control-plane & object methods bound to **`api DepotApi`**:
    - `GET /api/stats` -> `proto::DepotStats` (0-arg!)
    - `GET /api/buckets` -> `proto::BucketList` (0-arg!)
    - `POST /api/buckets` (`status: 201`) -> `proto::BucketConfig`
    - `GET /api/buckets/{name}` -> `proto::BucketConfig`
    - `PATCH /api/buckets/{name}` -> `proto::BucketConfig`
    - `DELETE /api/buckets/{name}` (`status: 204`) -> `proto::Empty`
    - `GET /api/buckets/{name}/objects` -> `proto::ObjectList`
    - `POST /api/objects` (`status: 201`) -> `proto::ObjectMeta` (JSON put)
    - `GET /api/objects/{bucket}/{key}` -> `proto::ObjectResp`
    - `DELETE /api/objects/{bucket}/{key}` (`status: 204`) -> `proto::Empty`
- Tests in `router/tests/router_test.hl`: end-to-end tests across `Local` and `Mount` buckets (plus the exhaustive `.Other(name)` → `BackendDown` arm), quota enforcement, idempotency key duplicate rejection, cache hit/invalidation, delete + 404.

### 5. `gateway/` (Layer 2 — Binary #1: `main locus DepotGateway`)
Imports `../proto`, `../policy`, `../catalog`, `../backends`, `../router`.
- `DepotFallback` (`@unbounded fn handle(req: std::http::Request) -> std::http::Response`):
  - `GET /healthz` -> `200 application/json {"ok":true,"service":"depot"}`
  - `GET /` -> `200 text/html` compact Depot status & API index page
  - `404` otherwise.
- Local role-group bindings (`domain_g`, `edge_g`, `catalog_g`, `backends_g`, `router_g`, `no_net_g`; `net_g` is imported from `policy/law.hl`).
- `main locus DepotGateway`:
  - **`claims { adopt DepotGatewayLaw; }`** — ZERO inline claims; all laws come from [`policy/law.hl`](./policy/law.hl) and are enforced by `hale check --matrix .`.
  - Serves `router::DepotApi` over `http::Rest` (`bind: "127.0.0.1:8095"`, `codec: json`, `anonymous: "public"`, `fallback: self.front`).
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
  - `placement`: `router: cooperative(pool = work);` (plain pool — NO `where async_io` because it touches blocking `std::io::fs`!), `web: cooperative(pool = edge) where async_io;`, `front: cooperative(pool = edge) where async_io;`.
- Must pass **`hale check --matrix .`**, **`Toolchain::verify ./gateway`** (`0 findings`!), and `Toolchain::build ./gateway`!

### 6. `replicator/` (Layer 2 — Binary #2: `main locus ReplicatorWorker`)
Imports ONLY `../proto` and `../policy` (strictly independent binary — zero direct dependency on `catalog/` or `backends/`!).
- `@form(heap)` `ReplicationQueue` (`heap jobs of proto::ObjectEvent ordered_by min target_delay;`).
- `@form(ring_buffer, cap = 64)` `AuditRing` (`pool events of proto::ObjectEvent;`).
- `@sealed locus Replicator`:
  - `bus { subscribe proto::ObjectChanged as on_object; }`
  - Tracks `ItemCount` counters (`total_events`, `put_events`, `delete_events`, `queued_jobs`), pushes into `AuditRing` and `ReplicationQueue` on `"put"`.
- Local role-group bindings: `domain_g = { Replicator }`, `no_net_g = { Replicator }`, `edge_g = { } may_be_empty;` (`net_g` imported from `policy/law.hl`).
- `main locus ReplicatorWorker`:
  - **`claims { adopt DepotReplicatorLaw; }`** — ZERO inline claims; all laws come from [`policy/law.hl`](./policy/law.hl).
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
  - `run() { while !self.draining { std::time::sleep(100ms); } }`
- Must pass **`hale check --matrix .`**, **`Toolchain::verify ./replicator`** (`0 findings`!), and `Toolchain::build ./replicator`!

### 7. `fleet/` (Layer 3 — `fleet locus DepotFleet`)
Imports `../gateway`, `../replicator`, `../proto`.
- `params { gw: gateway::DepotGateway; rep: replicator::ReplicatorWorker; }`
- `placement { gw: replicas(1); rep: replicas(2); }`
- `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
- `claims`:
  - `single_object_writer_across_fleet: count publishers(topic proto::ObjectChanged) == 1;`
  - `replicators_consume_events: require subscribes(some rep, topic proto::ObjectChanged);`
- Must pass **`hale fleet check ./fleet`** with derived route `gw-0 -> rep-0, rep-1`!

---

## Global Verification Gate (Every Stage Must Keep Green)
1. **`hale check --matrix .`** (enforces `policy/law.hl` across every binary entrypoint in `hale.toml`) & **`hale check --units ./proto`**
2. `Toolchain::test` on `./proto`, `./catalog`, `./backends`, `./router` (all tests pass, zero stdout!)
3. **`Toolchain::verify`** on `./gateway` and `./replicator` (**`0 findings`**!)
4. `Toolchain::build` on `./gateway` and `./replicator`
5. **`hale fleet check ./fleet`** (proving `gw-0 -> rep-0, rep-1` + cross-binary claims!)
6. Live HTTP E2E smoke test (`sh smoke_e2e.sh`) + `sh handbook/verify_handbook.sh`!
