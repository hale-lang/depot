# `depot` — Unified Object Storage Gateway in Hale 0.41 (`LocalFs` + `NAS` + `S3`)

**Goal:** Build **Depot**, a real, idiomatic multi-seed + multi-binary Hale 0.41 object storage gateway that unifies **local drives (`LocalFs`)**, **mounted NAS shares (`Nas`)**, and **S3-compatible object stores (`S3`)** behind one canonical systems API and policy router — with compiler-proven architectural laws (`constitution`, `claims`, `@sealed`, `closure`, `fleet locus`).

> **Handbook:** Every engineer on this repo has the **Hale Agent Handbook (v2.2)** in `handbook/` (`handbook/HANDBOOK.md`, `handbook/topics/*.md`, `handbook/recipes/tower/`, `handbook/recipes/fleet/`). Read ONLY the relevant handbook nodes and use **`Toolchain::doc`** for exact stdlib signatures (`std::crypto`, `std::hex`, `std::io::fs`, `std::http`, `std::secret`, `std::bytes`, etc.). Always use **`Toolchain::check`**, **`Toolchain::verify`**, **`Toolchain::test`**, **`Toolchain::build`**, and **`Toolchain::fmt`** — avoid shell `hale` calls (only `hale fleet check ./fleet` needs `Ops::exec`).

---

## Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto):  proto/        Types, distinct IDs, @wire_case enums, x?: T, topic ObjectChanged, constitution DepotLaw
Layer 1 (domain Σ):      catalog/      @sealed BucketCatalog (@form(hashmap), @form(vec) journal, closure quota_valid, atomic save)
                         backends/     @sealed LocalFsBackend, @sealed NasBackend (mount sentinel + same-mount .tmp), @sealed S3Backend (SigV4 + std::secret::Credential)
                         router/       @sealed StorageRouter (@form(lru_cache), policy routing, quota gate, bus publisher, api DepotApi)
Layer 2 (binaries ⊥):    gateway/      main locus DepotGateway (adopt DepotLaw, avoiding router_g, http::Rest + fallback: S3 data plane, unix bus binding)
                         replicator/   main locus ReplicatorWorker (@form(heap) mirror/scrub queue, @form(ring_buffer) audit trail, unix bus binding)
Layer 3 (Multi-Σ):       fleet/        fleet locus DepotFleet (composes gateway + replicator over unix route, verified by `hale fleet check ./fleet`)
```

---

## Seed-by-Seed Specification

### 1. `proto/` (Layer 0 — PURE `Σ-proto` ONLY! NO publishing loci!)
Keep `proto/` free of publishing loci so subscriber binaries (`replicator/`) importing `proto/` never pull publisher declarations into their fleet topology!
- `BackendKind`: `@wire_case(snake) type BackendKind = enum { LocalFs, Nas, S3 };`
- `StorageClass`: `@wire_case(snake) type StorageClass = enum { Hot, Warm, Cold };`
- `BucketConfig`: `name: String`, `storage_class: StorageClass = StorageClass::Hot`, `backend: BackendKind = BackendKind::LocalFs`, `max_bytes: Int = 104857600`, `used_bytes: Int = 0`, `object_count: Int = 0`, `created_at: Time`, `updated_at: Time`.
- `CreateBucket`: `name: String`, `storage_class: StorageClass = StorageClass::Hot`, `backend: BackendKind = BackendKind::LocalFs`, `max_bytes: Int = 104857600`.
- `PatchBucket`: `name: String`, `storage_class?: StorageClass`, `backend?: BackendKind`, `max_bytes?: Int`.
- `BucketKey`: `name: String`.
- `ObjectMeta`: `id: String` (canonical `"<bucket>/<key>"`), `bucket: String`, `key: String`, `size: Int`, `sha256: String`, `content_type: String`, `backend: BackendKind`, `created_at: Time`, `updated_at: Time`.
- `PutObjectReq`: `bucket: String`, `key: String`, `content_type: String = "application/octet-stream"`, `body: String`, `idempotency_key?: String`.
- `ObjectKeyReq`: `bucket: String`, `key: String`.
- `ObjectResp`: `meta: ObjectMeta`, `body: String`.
- `BucketList`: `total: Int`, `buckets: bounded[BucketConfig; 64]`.
- `ObjectList`: `bucket: String`, `total: Int`, `objects: bounded[ObjectMeta; 256]`.
- `DepotStats`: `buckets: Int`, `objects: Int`, `total_bytes: Int`, `local_ok: Bool`, `nas_ok: Bool`, `s3_configured: Bool`.
- `Empty { }`
- `DepotError`: `@not_found NotFound(String)`, `@conflict Conflict(String)`, `Invalid(String)`, `QuotaExceeded(String)`, `BackendDown(String)`, `Internal(String)`.
- `ObjectEvent`: `bucket: String`, `key: String`, `kind: String` (`"put" | "deleted"`), `backend: BackendKind`, `size: Int`, `sha256: String`, `priority: Int` (`1` = urgent/hot mirror, `5` = normal scrub).
- `topic ObjectChanged { payload: ObjectEvent; subject: "depot.object.changed"; }`
- `constitution DepotLaw`:
  - `catalog_is_sealed: require sealed(all catalog_g);`
  - `backends_are_sealed: require sealed(all backends_g);`
  - `router_is_sealed: require sealed(all router_g);`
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

### 3. `backends/` (Layer 1 — `@sealed` Storage Drivers: `LocalFs`, `Nas`, `S3`)
Imports `../proto` as `proto`.
- **`@sealed locus LocalFsBackend`:**
  - `params`: `root_dir: String = "/tmp/depot-local"`.
  - Stores object payloads cleanly under `<root_dir>/<bucket>/<safe_key_path>` with `mkdir_all`, writes `.tmp` + atomic `rename`, computes/verifies `proto::sha256_hex`, rejects any invalid bucket/key via `proto::validate_*`.
  - Methods: `healthy() -> Bool`, `put(bucket, key, data) -> String fallible(proto::DepotError)` (returns `sha256`), `get(bucket, key) -> String fallible(proto::DepotError)`, `head_size(bucket, key) -> Int fallible(proto::DepotError)`, `remove(bucket, key) fallible(proto::DepotError)`.
- **`@sealed locus NasBackend`:**
  - `params`: `mount_dir: String = ""`, `sentinel_file: String = ".depot-mounted"`.
  - **Mount-liveness protection:** `healthy()` checks `len(self.mount_dir) > 0 && std::io::fs::file_exists(self.mount_dir + "/" + self.sentinel_file)`. If unmounted/missing sentinel, EVERY `put`/`get`/`remove` immediately fails with **`proto::DepotError::BackendDown("nas mount unavailable")`** — NEVER silently writing onto the local root disk!
  - **Same-mount atomic staging:** Writes `<mount_dir>/.staging/<pid>-<seq>.tmp` inside `mount_dir` and `rename`s to `<mount_dir>/<bucket>/<key>` so renames never fail with `EXDEV` across filesystems!
- **`@sealed locus S3Backend`:**
  - `params`: `endpoint: String = ""`, `region: String = "us-east-1"`, `access_key_id: String = ""`, `secret: std::secret::Credential = std::secret::Credential { vault: "depot-s3-secret" }`.
  - `configured() -> Bool` (`len(self.endpoint) > 0 && len(self.access_key_id) > 0`).
  - Pure helper **`sigv4_auth_header(method, host, path, query, payload_sha256, amz_date, date_stamp, region, access_key, secret_key) -> String`** implementing real AWS Signature Version 4 using `std::crypto::hmac_sha256`, `std::crypto::sha256`, and `std::hex::encode`!
  - `put`, `get`, `remove` methods: return `BackendDown("s3 backend not configured")` if `!self.configured()`, otherwise build the SigV4-signed `std::http::ClientRequest` (consuming `self.secret.reveal_text()` under Hale's single-statement wire rule or inside a `@secret` parameter!) and call `std::http::request(...)`.
- Tests in `backends/tests/backends_test.hl`:
  - Real `LocalFsBackend` put/get/head/delete + SHA-256 verification + traversal rejection + temp cleanup in `dissolve()`.
  - Real `NasBackend` testing BOTH **unmounted (missing sentinel) → `BackendDown`** AND **mounted (sentinel present) → atomic put/get/delete**!
  - Real `S3Backend` SigV4 signing vector test (verifying exact `AWS4-HMAC-SHA256 Credential=... SignedHeaders=... Signature=<64-hex-chars>` format & determinism!) + unconfigured `BackendDown` check.

### 4. `router/` (Layer 1 — `@sealed` Policy Router, Quota Gate, LRU Cache & `api DepotApi`)
Imports `../proto`, `../catalog`, `../backends`.
- `@form(lru_cache, cap = 256)` `MetaCache` (`pool entries of proto::ObjectMeta indexed_by id;`) and `@form(lru_cache, cap = 256)` `IdemCache` for idempotency keys.
- `@sealed locus StorageRouter`:
  - Owns `catalog: catalog::BucketCatalog`, `local: backends::LocalFsBackend`, `nas: backends::NasBackend`, `s3: backends::S3Backend`, `meta_cache: MetaCache`, `idem: IdemCache`.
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
- Tests in `router/tests/router_test.hl`: end-to-end tests across `LocalFs` and `Nas` buckets, quota enforcement, idempotency key duplicate rejection, cache hit/invalidation, delete + 404.

### 5. `gateway/` (Layer 2 — Binary #1: `main locus DepotGateway`)
Imports `../proto`, `../catalog`, `../backends`, `../router`.
- `DepotFallback` (`@unbounded fn handle(req: std::http::Request) -> std::http::Response`):
  - `GET /healthz` -> `200 application/json {"ok":true,"service":"depot"}`
  - `GET /` -> `200 text/html` compact Depot status & API index page
  - `404` otherwise.
  *(Never touches `catalog` or `backends` directly — proven by `claims`!)*
- Groups: `edge_g = { DepotFallback }`, `catalog_g = { catalog::BucketCatalog }`, `backends_g = { backends::LocalFsBackend, backends::NasBackend, backends::S3Backend }`, `router_g = { router::StorageRouter }`, `net_g = { std::http::* }`.
- `main locus DepotGateway`:
  - **`claims { ... }`** (all compiler-proven!):
    1. `adopt DepotLaw;` *(named BARE!)*
    2. `edge_never_bypasses_router_to_backends: forbid reaches(edge_g, backends_g) avoiding router_g;`
    3. `edge_never_bypasses_router_to_catalog: forbid reaches(edge_g, catalog_g) avoiding router_g;`
    4. `catalog_never_dials_http: forbid reaches(catalog_g, net_g);`
    5. `edge_never_touches_secrets: forbid reaches(edge_g, effects(secret_use));`
    6. `one_object_event_publisher: count publishers(topic proto::ObjectChanged) == 1;`
  - Serves `router::DepotApi` over `http::Rest` (`bind: "127.0.0.1:8095"`, `codec: json`, `anonymous: "public"`, `fallback: self.front`).
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
  - `placement`: `router: cooperative(pool = work);` (plain pool — NO `where async_io` because it touches blocking `std::io::fs`!), `web: cooperative(pool = edge) where async_io;`, `front: cooperative(pool = edge) where async_io;`.
- Must pass **`Toolchain::verify ./gateway`** (`0 findings`!) and `Toolchain::build ./gateway`!

### 6. `replicator/` (Layer 2 — Binary #2: `main locus ReplicatorWorker`)
Imports ONLY `../proto` as `proto` (strictly independent binary — zero direct dependency on `catalog/` or `backends/`!).
- `@form(heap)` `ReplicationQueue` (`heap jobs of proto::ObjectEvent ordered_by min priority;`).
- `@form(ring_buffer, cap = 64)` `AuditRing` (`pool events of proto::ObjectEvent;`).
- `@sealed locus Replicator`:
  - `bus { subscribe proto::ObjectChanged as on_object; }`
  - Tracks `total_events`, `put_events`, `delete_events`, `queued_jobs`, pushes into `AuditRing` and `ReplicationQueue` on `"put"`.
- `main locus ReplicatorWorker`:
  - `claims`: `replicator_is_sealed: require sealed(all rep_g);` and `replicator_listens: require subscribes(some rep_g, topic proto::ObjectChanged);`.
  - `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
  - `run() { while !self.draining { std::time::sleep(100ms); } }`
- Must pass **`Toolchain::verify ./replicator`** (`0 findings`!) and `Toolchain::build ./replicator`!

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
1. `Toolchain::check` on `./proto`, `./catalog`, `./backends`, `./router`, `./gateway`, `./replicator`
2. `Toolchain::test` on `./proto`, `./catalog`, `./backends`, `./router` (all tests pass, zero stdout!)
3. **`Toolchain::verify`** on `./gateway` and `./replicator` (**`0 findings`**!)
4. `Toolchain::build` on `./gateway` and `./replicator`
5. **`hale fleet check ./fleet`** (proving `gw-0 -> rep-0, rep-1` + cross-binary claims!)
6. Live HTTP E2E smoke test against the built `./gateway/gateway` binary + `HANDBOOK_GAPS.md` friction report!
