# SEAMS.md — Depot seam contracts (LOCKED)

Layer-0 `proto/` is implemented and green (`check` / `test` / `verify` 0 findings / `fmt`).
Every seed below MUST import `proto/` exactly as `import "../proto" as proto;` (tests: `import ".." as proto;`).
Signatures here are **locked** — later stages implement to these names, parameters, and error types.
If a compiler constraint forces a deviation, adapt minimally and record it in `HANDBOOK_GAPS.md`.

## 0. What `proto/` & `policy/` export (Layer 0 — single source of truth)

Units & strong types (`proto/proto.hl`, audited by `hale check --units ./proto`):
- `unit B; unit KiB = 1024 B; unit MiB = 1024 KiB; unit GiB = 1024 MiB; type ByteCount = quantity Int in B;` (use `0KiB` for zero — `0B` lexes as binary prefix!)
- `type ItemCount = Int { range: 0..1_000_000_000; }` (`fits in: u32`)
- `type PriorityLevel = Int { range: 1..=10; }` (`fits in: u8`, auto-validated on JSON decode)
- `Empty { }`
- `@wire_case(snake) BackendKind = enum { Local, Mount, Object, Other(String) `json:",other"`, }` → wire: `"local" | "mount" | "object"`; an unknown name (e.g. `"azureblob"`) decodes to `Other(name)` and re-encodes identically; auto `parse`/`name`/`variants`/`index`.
- `@wire_case(snake) StorageClass = enum { Hot, Warm, Cold }` → wire: `"hot" | "warm" | "cold"`.
- `BucketConfig { name; storage_class = Hot; backend = Local; max_bytes: ByteCount = 100MiB; used_bytes: ByteCount = 0KiB; object_count: ItemCount = 0; created_at: Time; updated_at: Time }`
- `CreateBucket { name; storage_class = Hot; backend = Local; max_bytes: ByteCount = 100MiB }`
- `PatchBucket { name; storage_class?: StorageClass; backend?: BackendKind; max_bytes?: ByteCount }` (auto `has_*`; decode with `api_decode`)
- `BucketKey { name }`
- `ObjectMeta { id; bucket; key; size: ByteCount; sha256; content_type; backend; created_at; updated_at }` — `id == proto::object_id(bucket, key)` == `"<bucket>/<key>"`.
- `PutObjectReq { bucket; key; content_type = "application/octet-stream"; body; idempotency_key? }`
- `ObjectKeyReq { bucket; key }`
- `ObjectResp { meta: ObjectMeta; body: String }`
- `BucketList { total: ItemCount; buckets: bounded[BucketConfig; 64] }`
- `ObjectList { bucket; total: ItemCount; objects: bounded[ObjectMeta; 256] }`
- `DepotStats { buckets: ItemCount; objects: ItemCount; total_bytes: ByteCount; local_ok; mount_ok; object_configured }`
- `DepotError = enum { @not_found NotFound(String), @conflict Conflict(String), Invalid(String), QuotaExceeded(String), BackendDown(String), Internal(String) }` — THE single error type for every Layer-1 method below (`fallible(proto::DepotError)`).
- `ObjectEvent { bucket; key; kind; backend; size: ByteCount; sha256; priority: PriorityLevel = 5; target_delay: Duration = 5s }` — `kind` is `"put"` | `"deleted"`.
- `topic ObjectChanged { payload: ObjectEvent; subject: "depot.object.changed"; }`
- **Shared constitution (`policy/law.hl`):** Single source of truth for ALL architectural laws (`DepotBase extends std::law::Standard` → `DepotGatewayLaw`, `DepotNodeLaw` + shared `net_g`). Inspect with `hale doc ./policy` and enforce across all binaries with `hale check --matrix .`!

Pure helpers (infallible, no state):
- `fn validate_bucket_name(s: String) -> Bool` — `[a-z0-9-]`, 2..48 codepoints.
- `fn validate_object_key(k: String) -> Bool` — 1..256 cp, no leading `/`, no empty/`..` segments, no `\`. (NUL unspellable in Hale String.)
- `fn object_id(bucket: String, key: String) -> String` — `bucket + "/" + key`.
- `fn sha256_hex(data: String) -> String` — lowercase hex (verified vs known vectors).

`proto/` holds **ZERO loci** (no publishers, no `bus`) — the storage node (`node/`) imports it freely.

## 1. `catalog/` seam (CatalogDev)

`import "../proto" as proto;` — MUST NOT touch `std::http::*` or `std::secret::*` (proven by gateway claims).

```hale
type JournalEntry {
    kind: String;        // "create_bucket" | "patch_bucket" | "delete_bucket" | "put" | "delete"
    target: String;      // bucket name or object id
    delta_bytes: Int;    // +size on put (delta vs previous size on overwrite), -size on delete
    at: Time;
}

@form(hashmap) locus BucketTable { capacity { pool entries of proto::BucketConfig indexed_by name; } }
@form(hashmap) locus ObjectTable { capacity { pool entries of proto::ObjectMeta indexed_by id; } }
@form(vec)     locus CatalogJournal { capacity { heap items of JournalEntry; } }

@sealed locus BucketCatalog {
    params {
        data_file: String = "";
        total_used: Int = 0;
        total_limit: Int = 0;
        buckets: BucketTable;
        objects: ObjectTable;
        journal: CatalogJournal;
    }
    // closure quota_non_negative (epoch tick) + on_failure restart policy in router

    fn create_bucket(req: proto::CreateBucket) -> proto::BucketConfig fallible(proto::DepotError);
    fn patch_bucket(req: proto::PatchBucket) -> proto::BucketConfig fallible(proto::DepotError);
        // Conflict when shrinking max_bytes below current used_bytes; Conflict on duplicate create
    fn get_bucket(req: proto::BucketKey) -> proto::BucketConfig fallible(proto::DepotError);
    fn list_buckets(req: proto::Empty) -> proto::BucketList;                      // infallible, 0-arg api shape
    fn delete_bucket(req: proto::BucketKey) -> proto::Empty fallible(proto::DepotError); // Conflict if non-empty
    fn check_quota(bucket: String, key: String, new_size: Int) -> Int fallible(proto::DepotError);
        // returns the NET byte delta (new_size, minus old size when overwriting);
        // QuotaExceeded when used_bytes + delta > max_bytes OR total_used + delta > total_limit
    fn record_put(meta: proto::ObjectMeta) -> () fallible(proto::DepotError);
    fn get_object(req: proto::ObjectKeyReq) -> proto::ObjectMeta fallible(proto::DepotError);
    fn list_objects(req: proto::ObjectKeyReq) -> proto::ObjectList;               // infallible, 0-arg api shape
    fn record_delete(bucket: String, key: String) -> () fallible(proto::DepotError);
    fn stats(req: proto::Empty) -> proto::DepotStats;                             // infallible, 0-arg api shape
}
```

Rules: atomic JSON save (`mkdir_all` + `.tmp` + `rename`), loaded in `birth()` when `data_file` non-empty;
journal every mutation; `total_used` conserves `bytes_added - bytes_removed`.
Tests: `catalog/tests/catalog_test.hl`, temp files under `/tmp` keyed by `std::process::pid()`, cleanup in `dissolve()`.

## 2. `backends/` seam (BackendsDev)

`import "../proto" as proto;`. All data-plane methods `fallible(proto::DepotError)`.

```hale
@sealed locus LocalBackend {
    params { root_dir: String = "/tmp/depot-local"; }
    fn kind() -> proto::BackendKind;                                          // == BackendKind::Local
    fn healthy() -> Bool;                                                     // infallible
    fn put(bucket: String, key: String, data: String) -> String fallible(proto::DepotError); // returns sha256_hex
    fn get(bucket: String, key: String) -> String fallible(proto::DepotError);
    fn head_size(bucket: String, key: String) -> Int fallible(proto::DepotError);
    fn remove(bucket: String, key: String) -> () fallible(proto::DepotError); // STATEMENT-ONLY call: `b.remove(..) or fail ..;`
}

@sealed locus MountBackend {
    params { mount_dir: String = ""; sentinel_file: String = ".depot-mounted"; }
    fn kind() -> proto::BackendKind;   // == BackendKind::Mount
    fn healthy() -> Bool;   // len(mount_dir) > 0 && file_exists(mount_dir + "/" + sentinel_file)
    fn put(bucket: String, key: String, data: String) -> String fallible(proto::DepotError);
    fn get(bucket: String, key: String) -> String fallible(proto::DepotError);
    fn remove(bucket: String, key: String) -> () fallible(proto::DepotError);
    // EVERY data op: !healthy() -> fail proto::DepotError::BackendDown("mount unavailable")
    // staging: <mount_dir>/.staging/<pid>-<seq>.tmp then rename (same-mount, no EXDEV)
}

@sealed locus ObjectBackend {
    params {
        endpoint: String = "";
        region: String = "us-east-1";
        access_key_id: String = "";
        secret: std::secret::Credential = std::secret::Credential { vault: "depot-object-secret" };
    }
    fn kind() -> proto::BackendKind;   // == BackendKind::Object
    fn configured() -> Bool;   // len(endpoint) > 0 && len(access_key_id) > 0
    fn healthy() -> Bool;      // == configured()
    // PURE SigV4 helper (testable without network; secret passed as plain param, NOT revealed):
    fn sigv4_auth_header(
        method: String, host: String, path: String, query: String,
        payload_sha256: String, amz_date: String, date_stamp: String,
        region: String, access_key: String, secret_key: String,
    ) -> String;
        // -> "AWS4-HMAC-SHA256 Credential=<ak>/<stamp>/<region>/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=<64-hex>"
        // Signing surface is gated on proto::BackendKind::Object — a non-object kind never
        // touches the secret, so no signing logic lives in LocalBackend/MountBackend.
    fn put(bucket: String, key: String, data: String, content_type: String) -> String fallible(proto::DepotError);
    fn get(bucket: String, key: String) -> String fallible(proto::DepotError);
    fn remove(bucket: String, key: String) -> () fallible(proto::DepotError);
    // !configured() -> fail proto::DepotError::BackendDown("object backend not configured")
    // wire: std::http::ClientRequest via std::http::request(...); consume secret.reveal_text()
    // ONLY in the same statement as the outbound headers build (single-statement wire rule)
}
```

All backends validate via `proto::validate_bucket_name` / `proto::validate_object_key` first (`Invalid`).
Tests: `backends/tests/backends_test.hl` — real Local round-trip; Mount unmounted→`BackendDown` AND mounted round-trip;
SigV4 determinism + `AWS4-HMAC-SHA256 ... Signature=<64 hex>` format (use a fake secret string via the pure helper).

## 3. `router/` seam (Integrator)

`import "../proto" as proto; import "../catalog" as catalog; import "../tickets" as tickets;` — NO `../backends` import,
NO storage drivers in the router (the control plane mints one-time presigned URLs to the storage node instead).

```hale
@form(lru_cache, cap = 256) locus MetaCache { capacity { pool entries of proto::ObjectMeta indexed_by id; } }
@form(lru_cache, cap = 256) locus IdemCache { capacity { pool entries of SeenPut indexed_by idempotency_key; } }
    // NOTE: for IdemCache, store a small record `type SeenPut { idempotency_key: String; object_id: String; }`
    // (hashmap/lru `indexed_by` needs a String field on the stored record).

@sealed locus StorageRouter {
    params {
        catalog: catalog::BucketCatalog;
        signer: tickets::TicketSigner;
        meta_cache: MetaCache;
        idem: IdemCache;
        node_id: String = "node-1";
        node_url: String = "http://127.0.0.1:8096";
        ticket_ttl: Duration = 300s;
    }
    bus { publish proto::ObjectChanged; }
    on_failure(c: catalog::BucketCatalog, err: ClosureViolation) { restart(c) for 3; }

    // ── api DepotApi surface (0-arg fns for no-path-param routes; req type for routed ones) ──
    fn stats(req: proto::Empty) -> proto::DepotStats;
    fn list_buckets(req: proto::Empty) -> proto::BucketList;
    fn create_bucket(req: proto::CreateBucket) -> proto::BucketConfig fallible(proto::DepotError);
    fn get_bucket(req: proto::BucketKey) -> proto::BucketConfig fallible(proto::DepotError);
    fn patch_bucket(req: proto::PatchBucket) -> proto::BucketConfig fallible(proto::DepotError);
    fn delete_bucket(req: proto::BucketKey) -> proto::Empty fallible(proto::DepotError);
    fn list_objects(req: proto::BucketKey) -> proto::ObjectList;
    fn request_upload(req: proto::UploadTicketReq) -> proto::UploadTicketResp fallible(proto::DepotError);  // status 201
    fn commit_upload(req: proto::CommitNotice) -> proto::ObjectMeta fallible(proto::DepotError);
    fn get_object(req: proto::ObjectKeyReq) -> proto::DownloadTicketResp fallible(proto::DepotError);
    fn delete_object(req: proto::ObjectKeyReq) -> proto::Empty fallible(proto::DepotError);     // status 204
    fn admin_status_snapshot() -> proto::AdminStatusResp;   // zero-arg admin row (see the api block)
}

api DepotApi {
    // ── admin plane: declarative rows gated by the `admin` role ──
    // `requires: [admin]` is enforced by the surface's own `principals:`
    // (`admin::OperatorBearer`, a `std::api::BearerSource`) and `roles:`
    // (`admin::AdminRoles`, a `std::api::RoleSource`) — never by a hand-written
    // handler. A refusal is `403` when the caller holds no `admin` role (the
    // anonymous `public` principal) and `401` when `OperatorBearer` rejects the
    // bearer. `role admin;` is declared in `router.hl`; the `ws::Hub` binding
    // for `proto::AdminActivity` carries the same `requires: [admin]`, and the
    // redundant `/admin/v1/events` SSE endpoint does NOT exist.
    rpc StorageRouter::admin_status_snapshot at "GET /admin/v1/status" requires: [admin];
    rpc StorageRouter::list_nodes           at "GET /admin/v1/nodes" requires: [admin];
    rpc StorageRouter::recent_activity      at "GET /admin/v1/activity" requires: [admin];
    rpc StorageRouter::stats          at "GET /api/stats";
    rpc StorageRouter::list_buckets   at "GET /api/buckets";
    rpc StorageRouter::create_bucket  at "POST /api/buckets" status: 201;
    rpc StorageRouter::get_bucket     at "GET /api/buckets/{name}";
    rpc StorageRouter::patch_bucket   at "PATCH /api/buckets/{name}";
    rpc StorageRouter::delete_bucket  at "DELETE /api/buckets/{name}" status: 204;
    rpc StorageRouter::list_objects   at "GET /api/buckets/{name}/objects";
    rpc StorageRouter::request_upload at "POST /api/uploads" status: 201;
    rpc StorageRouter::commit_upload  at "POST /api/commits";
    rpc StorageRouter::get_object     at "GET /api/objects/{bucket}/{key}";
    rpc StorageRouter::delete_object  at "DELETE /api/objects/{bucket}/{key}" status: 204;
}
```

Policy: route by bucket's `backend`; `catalog.check_quota` BEFORE minting a ticket AND re-checked on commit;
publish `proto::ObjectChanged <- ObjectEvent { .. }` after every successful commit/delete (router is the ONE publisher).
`GET /api/buckets/{name}/objects` maps `{name}` → `ObjectKeyReq { bucket: name, key: "" }` via `BucketKey` (list ignores key).

Tests: `router/tests/router_test.hl` — in-process `StorageRouter { .. }` construction + direct method calls
(no ports): upload ticket minting (quota gate before mint, duplicate idempotency → `Conflict`, exhaustive
`.Other(name)` → `BackendDown`), commit receipt verification + `ObjectChanged` "put", download ticket minting with
MetaCache read-through, delete + `ObjectChanged` "deleted", cache hit/miss counters, 404s.

## 4. `gateway/` seam (Integrator) — Layer 2 binary #1

`import "../proto" as proto; import "../policy" as policy; import "../catalog" as catalog; import "../tickets" as tickets; import "../router" as router;` — ZERO `../backends` import.

- Local role-group bindings (`net_g` is imported from `policy/law.hl`; ALL architectural laws live in `policy/law.hl`, NOT inline here):
  `domain_g = { catalog::BucketCatalog, tickets::TicketSigner, router::StorageRouter, admin::OperatorBearer, admin::AdminRoles, admin::StaticUi, admin::DepotMetrics }`, `catalog_g`, `router_g`, `edge_g`, `no_net_g`.
- `locus DepotFallback` with `@bounded_by(req) fn handle(req: std::http::Request) -> std::http::Response` —
  **the non-RPC edge routes only**, with zero auth or secret handles (no `op_auth` param, no `unauthorized()`
  helper, no admin or SSE branch): `GET /healthz` → 200 JSON; `GET /metrics` → `DepotMetrics.render(...)`; any
  other non-RPC `GET` path → the `StaticUi` SPA; else 404.
- **The admin plane is declarative, not hand-routed:** `api DepotApi` carries three additional rows —
  `rpc StorageRouter::admin_status_snapshot at "GET /admin/v1/status" requires: [admin]`,
  `rpc StorageRouter::list_nodes at "GET /admin/v1/nodes" requires: [admin]`,
  `rpc StorageRouter::recent_activity at "GET /admin/v1/activity" requires: [admin]` — enforced by
  `admin::OperatorBearer` (`std::api::BearerSource`) named as `principals:` and `admin::AdminRoles`
  (`std::api::RoleSource`, role `admin`) named as `roles:` on the exposure and on the mounted `ws::Hub`
  (`proto::AdminActivity: self.hub requires: [admin], bound: 64, on_full: drop_old;`). The redundant
  `/admin/v1/events` SSE endpoint is **removed**; `/admin/v1/ws` is the one live feed.
- `main locus DepotGateway`: **`claims { adopt DepotGatewayLaw; }`** (BARE; enforced across the repo by `hale check --matrix .`).
- `params`: router, front, `op_auth: admin::OperatorBearer`, `grants: admin::AdminRoles`, and
  `web: api::Exposure = api::serve(router::DepotApi, http::Rest { bind: "127.0.0.1:8095", codec: json, principals: self.op_auth, roles: self.grants, anonymous: "public", fallback: self.fallback, hubs: [("/admin/v1/ws", self.hub)] }, as: "web", receivers: { StorageRouter: self.router }, bound: 64, on_full: refuse);`
  — `anonymous: "public"` replaces the old `std::api::NoBearer`, so an anonymous admin call is
  `403` (the `public` principal holds no `admin` role) and a bad bearer is `401`.
- `bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }`
- `placement { router: cooperative(pool = work); web: cooperative(pool = edge) where async_io; front: cooperative(pool = edge) where async_io; }`
  (NO `where async_io` on router — it does blocking `std::io::fs`!)
- Gates: `hale check --matrix .`, `Toolchain::verify ./gateway` (0 findings), `Toolchain::build ./gateway`.

## 5. `nodestore/` + `node/` seam (Storage node) — Layer 1 engine + Layer 2 binary #2

The storage node absorbs the former `replicator/` (removed): it owns the storage drivers and the blob bytes,
redeems the gateway's one-time presigned tickets, and subscribes to `proto::ObjectChanged` to purge blobs and
queue replication work.

`nodestore/` imports ONLY `../proto`, `../backends`, `../tickets`:

- `ReplicationQueue`: `@form(heap)` `heap jobs of proto::ObjectEvent ordered_by min target_delay;`
- `AuditRing`: `@form(ring_buffer, cap = 64)` `pool events of proto::ObjectEvent;`
- `@sealed locus NodeEngine`: three drivers (`LocalBackend`, `MountBackend`, `ObjectBackend`), `tickets::TicketGate`
  (`TicketSigner` + single-use `UsedTickets` LRU), `audit`, `queue`, `node_id`, `gateway_url`, `ItemCount` counters,
  and `bus { subscribe proto::ObjectChanged as on_object; }` (`"put"` -> audit + queue; `"deleted"` -> audit +
  exhaustive `BackendKind` blob purge).
- `@sealed locus NodeHttp` (`std::http::Handler`) owning `engine: NodeEngine`: `GET /healthz`,
  `GET /node/stats`, `PUT /u/:ticket_id`, `GET /d/:ticket_id` (403 sig, 410 expiry/spent, 400 size/sha256,
  503 backend down, 500 sha mismatch, 200 committed `ObjectMeta` / raw bytes + `ETag`).

`node/main.hl` (`main locus StorageNode`): `import "../proto" as proto; import "../policy" as policy;
import "../backends" as backends; import "../tickets" as tickets; import "../nodestore" as nodestore;`

- Local role-group bindings (`net_g` imported from `policy/law.hl`):
  `domain_g = { nodestore::NodeEngine, nodestore::NodeHttp }`,
  `local_backends_g = { backends::LocalBackend, backends::MountBackend }`,
  `no_net_g = { backends::LocalBackend, backends::MountBackend }`, `edge_g = { } may_be_empty;`.
- `main locus StorageNode`: **`claims { adopt DepotNodeLaw; }`** (ZERO inline claims!).
- `params`: `port: Int = 8096`, `engine: nodestore::NodeEngine`, `http: nodestore::NodeHttp { engine: self.engine }`,
  `web: std::http::Server { port: self.port, handler: self.http }`; `bindings { proto::ObjectChanged:
  unix("/tmp/depot-events.sock"); }` (the node is the SUBSCRIBER and creates the socket).
- Gates: `hale check --matrix .`, `Toolchain::verify ./node` (0 findings), `Toolchain::build ./node`.

## 6. `fleet/` seam (Integrator) — Layer 3

`import "../gateway" as gateway; import "../node" as node; import "../proto" as proto;`

```hale
fleet locus DepotFleet {
    params { gw: gateway::DepotGateway; nd: node::StorageNode; }
    placement { gw: replicas(1); nd: replicas(2); }
    bindings { proto::ObjectChanged: unix("/tmp/depot-events.sock"); }
    claims {
        single_object_writer_across_fleet: count publishers(topic proto::ObjectChanged) == 1;
        node_consumes_events: require subscribes(some nd, topic proto::ObjectChanged);
    }
}
```

Gate: `hale fleet check ./fleet` (derived route `gw-0 -> nd-0, nd-1`). Socket path MUST be
`/tmp/depot-events.sock` in all three `bindings` blocks.

## 7. Hale gotchas already hit (all stages, don't re-litigate)

1. **No `\u{...}` / `\xNN` escapes in Hale string literals** (lex errors). `\\` (escaped backslash) and `\"` ARE fine. Use codepoint checks (`cp_at` / `bytes_view.byte_at`) for control chars, never regex escapes.
2. **`std::regex::matches(s, re)` is EXACT full-string match, and `std::regex::find` returned -1 even for plain literals in probing** — do NOT use `std::regex` for validation; use `cp_at` loops / `starts_with` / `split`.
3. **Hale `String` is NUL-terminated**: a NUL byte truncates (`"a\0b"` constructed via Bytes reads back as `"a"`, len 1). NUL-in-key is unspellable — no runtime check needed.
4. **`or fail X` only inside `fallible` fns**; test `main`s use `or raise` with a `fallible(JsonError)` helper (or value fallbacks like `or proto::BackendKind::Local`).
5. **Fallback values on cross-seed enums need the import prefix**: `or proto::BackendKind::Local` (bare `BackendKind::Local` is "not a type of this seed" in tests).
6. **`fallible(A | B)` union syntax is rejected in fn signatures** (`parse error: expected ), got Pipe`) — pick one error type or nest.
7. **`match` is an expression with `->`**; `matches e { ... }` postfix syntax does not parse.
8. **`@form` loci: `.entries` (hashmap/lru), `.items` (vec), `.len()`, `push/set/insert` infallible, `get/remove/pop` fallible.** `bounded[T; N]`: `.count()`, `.push(v) or discard`.
9. **`std::bytes::from_int(n)` yields ONE byte (low 8 bits)**, not a codepoint.
10. **`std::crypto::sha256(Bytes) -> Bytes` (infallible), `std::hex::encode(Bytes) -> String` (infallible), `std::bytes::from_string(String) -> Bytes`** — that trio is `sha256_hex`.
11. **`std::io::fs::mkdir` is single-level**; use the handbook `mkdir_all` pattern + `.tmp` + `rename` for atomic saves.
12. **`std::secret::Credential::reveal_text()`**: consume in the SAME statement as the outbound wire write; never `let`-bind. **The taint rule is stricter than that** (found in `backends/`): a revealed value may reach the wire write only through primitives the checker deems pure ("compute their result from their arguments alone"). `std::hex::encode` is classified as a RETAINING text sink, so `headers: "…" + std::hex::encode(std::crypto::hmac_sha256(…reveal_text()…))` is REJECTED even inside the one wire statement. Working production shape: nest the whole HMAC key chain inline in the `headers:` expression and render the digest with a hand-rolled `hex_lower(Bytes)` built from `table[hi..hi+1]` (arithmetic + the builtin slice operator). Keep the pure seam (`sigv4_auth_header`) on `std::hex::encode` for test vectors, where the secret is a plain argument and no reveal happens. A `@secret` fn parameter may not be `let`-bound, returned, or passed to a non-pure call, so a separate "sign with the secret" helper is impossible — the chain must be inline.
13. **Tests print NOTHING to stdout on pass** (`eprintln` ok); isolate temp files by `std::process::pid()`; clean up in `dissolve()`.
14. **`hale run` needs `fn main` in `main.hl` of the target dir**; `hale test`/`Toolchain::build` are the reliable runners.
15. **`or { … }` block form needs a trailing `;`** on the statement: `std::io::fs::rename(tmp, full) or { …; fail E::Internal("…"); };`. Without it the parser reports `parse error: expected ;, got Return` plus cascading `expected top-level declaration, got RBrace` errors far below.
16. **Value-position `or` fallbacks must match the SUCCESS type**: `let v = f() or proto::DepotError::Internal(..)` is a type error when `f()` returns `String`. Capture error variants with a helper `fn … -> String` doing `f(..) or { return kind_of(err); }`.
17. **`std::hex::decode(String) -> Bytes fallible(ParseError)`** — success type is `Bytes`, not an enum; `match … { .Ok(_) -> … }` on it is a type error. Test hex-ness with `let d = std::hex::decode(s) or { return false; }; len(d) == 32`.
18. **No `rmdir` in the stdlib, and `std::io::fs::unlink` REFUSES a directory** (`IoError kind=permission_denied`). Under `hale test`, `std::process::run` is denied too (`IoError kind=not_found`, even for `/bin/rm`), so a test can purge payload FILES recursively but cannot remove the empty directory tree — leave the pid-keyed root and let QA's smoke script sweep `/tmp/depot-backends-test-*`. Never rely on shell-out cleanup in a test.
19. **Directory walk is `std::io::fs::list_dir_at(dir, i)` + `list_dir_count(dir)`** (both `fallible(IoError)`); there is no `readdir` returning a list.
20. **S3 wire shape**: `std::http::ClientRequest { method, url: std::http::Url, headers: String, body: Bytes, follow_redirects: 0, ca_file: "" }` then `std::http::request(..) fallible(std::http::HttpError)`; `std::http::parse_url(endpoint)` gives scheme/host/port. Sign the Host header WITHOUT `:443`/`:80` (add a non-default port only).
21. **A multi-line `fn` signature with a trailing comma before `)` parse-fails** (`parse error: expected parameter name, got RParen`) — keep parameter lists on one line, or drop the trailing comma.
22. **`api` route params must name fields of the request record.** `rpc StorageRouter::list_objects at "GET /api/buckets/{name}/objects"` is a HARD ERROR when the handler takes `proto::ObjectKeyReq` (`the parameter {name} names no field of its request`). Fix: keep the route string locked and take `proto::BucketKey` (has `name`), mapping to `ObjectKeyReq { bucket: req.name, key: "" }` internally — SEAMS §3 explicitly allows this adaptation.
23. **`@form(lru_cache)` has NO `.entries` iteration** (`codegen error: no field entries on locus MetaCache`). Only `put/get/contains/remove/len`. So a router cannot sweep its cache by bucket — invalidate per object id instead. Safe because `delete_bucket` can only succeed on an EMPTY bucket, and every object removal goes through `delete_object`, which removes that exact id.
24. **`put_object` populates MetaCache, so a read right after a write is a HIT.** To test a genuine cache MISS, build a SECOND router instance over the same `data_file` (cold cache) and read through it: miss 1, then hit.
25. **START ORDER FOR THE LIVE E2E SMOKE TEST: storage node FIRST, then gateway.** The gateway publishes `proto::ObjectChanged` over `unix("/tmp/depot-events.sock")`; if nothing has created the socket, the gateway's birth fails hard with `Hale structural failure: bus binding for subject depot.object.changed (unix:///tmp/depot-events.sock) could not be realized — a declared binding the broker cannot honor fails the declaring locus's birth`. The storage node (subscriber) creates the socket; so QA's `smoke_e2e.sh` must `rm -f /tmp/depot-events.sock`, start `./node/node` with `DEPOT_TICKET_SECRET`, `DEPOT_LOCAL_ROOT`, `DEPOT_MOUNT_DIR`, `DEPOT_GATEWAY_URL`, `DEPOT_NODE_ID`, wait for the socket AND `:8096/healthz`, and only THEN start `./gateway/gateway` with `DEPOT_TICKET_SECRET`, `DEPOT_CATALOG_FILE`, `DEPOT_NODE_URL`, `DEPOT_NODE_ID`.
26. **MountBackend data path is `<mount>/<bucket>/<key>`** (bucket segment included), staging under `<mount>/.staging/`. A test asserting a mounted-share file must include the bucket segment: `<mount>/share/docs/report.txt`.
27. **`@form(lru_cache)` `indexed_by` needs a String field on the STORED record** — for idempotency keys store a wrapper record `SeenPut { idempotency_key: String; object_id: String; }`, not the request type.
