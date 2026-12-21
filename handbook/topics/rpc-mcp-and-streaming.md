# Repositories (`@repo`), MCP, Unix RPC, WebSocket Hubs & SSE

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [http-and-api.md](http-and-api.md) · [architecture-and-laws.md](architecture-and-laws.md) · [units-and-strong-types.md](units-and-strong-types.md) · [recipes/frontier/app/main.hl](../recipes/frontier/app/main.hl)

All five surfaces below are built into the compiler and documented directly via `hale doc` (`hale 0.53.0+` `#2529`: try `hale doc ws::Hub`, `hale doc mcp::Rpc`, `hale doc unix::Rpc`, `hale doc @repo`, `hale doc api::serve`, `hale doc takeover_raw`). Every signature and constraint below is compiler-verified with `hale verify` (`0 findings`) in [recipes/frontier/app/main.hl](../recipes/frontier/app/main.hl).

## 1. `@repo(T)` Repositories

`@repo(T)` declares a typed persistence locus for record `T`:

```hale
type JobId = distinct Int;

type Job {
    id: JobId `json:"id" db:"id,key"`;   // EXACTLY ONE `db:"name,key"` field required!
    title: String `json:"title"`;
}

type RepoError = enum {
    @not_found NotFound(String),
    @conflict Conflict(String),
    Invalid(String),
};

@form(hashmap)
locus JobTable {
    capacity { pool entries of Job indexed_by id; }
}

@sealed
@repo(Job)
locus JobRepo {
    params { table: JobTable = JobTable { }; }

    @effects(is: { reads(Job) })
    fn get(id: JobId) -> Job fallible(RepoError) {
        return self.table.get(id) or fail RepoError::NotFound("job not found");
    }

    @effects(is: { creates(Job) }) @not_idempotent @unbounded
    fn create(o: Job) -> Job fallible(RepoError) {
        self.table.set(o);
        return o;
    }

    @effects(is: { writes(Job) }) @idempotent @unbounded
    fn put(id: JobId, o: Job) -> Job fallible(RepoError) {
        self.table.set(o);
        return o;
    }

    @effects(is: { deletes(Job) }) @idempotent
    fn remove(id: JobId) fallible(RepoError) {
        self.table.remove(id) or fail RepoError::NotFound("job not found");
    }
}
```

### Hard `@repo` Rules (Hale 0.45)
1. **Program-seed & bare local record only:** `@repo(T)` is accepted ONLY in the program seed (refused in imported library seeds), and `T` must be a **bare identifier** naming a record declared in that same seed (`@repo(proto::Job)` does not parse on `0.45.0`). When `proto/` owns the wire type, mirror `type Job` locally in `app/` and convert with pure `to_wire`/`from_wire` helpers.
2. **Exact CRUD method set:** Must declare all four — `get(id: K) -> T`, `create(o: T) -> T`, `put(id: K, o: T) -> T`, `remove(id: K)` — where `K` matches the `db:"...,key"` field's type and all four share **one** `fallible(E)` error type. Extra methods (e.g. `all()`) are allowed and must also declare `@effects(is: { ... })`.
3. **Idempotency markers:** Every mutating class (`creates`, `writes`, `deletes`) MUST carry `@idempotent` or `@not_idempotent` (no default). `reads` MUST carry **neither**.
4. **Never serve a `@repo` locus directly in an `api` surface:** Compiler-generated `__rpc_*` methods have no state class and fail typecheck (`declares no state class`). Wrap `@repo` inside a `@sealed` service locus (`JobService`) and serve the service.

## 2. Mounted WebSocket Hub (`ws::Hub`) on `http::Rest`

A `ws::Hub` literal lives in `main locus` `params`. When mounted inside `http::Rest`, **omit `bind:`** (the REST listener owns the port), pass `hubs:` as a **list of `("/path", self.hub)` pairs**, and bind at least one topic stream in `bindings { }`:

```hale
main locus App {
    params {
        jobs: JobService = JobService { };
        front: Front = Front { };
        bearer: DevBearer = DevBearer { };
        hub: ws::Hub = ws::Hub { principals: self.bearer, as: "hub" };   // NO `bind:` when mounted!
        web: api::Exposure = api::serve(
            JobsApi,
            http::Rest {
                bind: "127.0.0.1:8096",
                codec: json,
                principals: self.bearer,
                anonymous: "public",
                fallback: self.front,
                hubs: [("/ws/jobs", self.hub)],   // list of pairs, NOT a map!
            },
            as: "web",
            receivers: { JobService: self.jobs },
            bound: 64,
            on_full: refuse,
        );
    }

    bindings {
        // Streams require `bound:` and `on_full: drop_old` (or `drop_new`); `refuse` is forbidden on streams!
        JobChanged: self.hub requires: [], bound: 64, on_full: drop_old;
    }
}
```

## 3. Server-Sent Events (`std::http::SseWriter` + `BodyWriter`)

Stream SSE from a `fallback:` handler (`@unbounded fn handle(req: std::http::Request) -> std::http::Response`) over `req.conn_fd`:

```hale
if req.method == "GET" && req.path == "/events" {
    let body = std::http::BodyWriter {
        conn_fd: req.conn_fd,
        status: 200,
        content_type: "text/event-stream",
        headers: "",
    };
    let sse = std::http::SseWriter {
        conn_fd: req.conn_fd,
        status: 200,
        headers: "",
        body: body,
    };
    let ready = std::http::SseEvent {
        data: r#"{"ok":true}"#,
        event: "ready",
        id: "",
        retry: 0ns,
    };
    sse.event(ready) or { return sse.end(); };
    return sse.end();
}
```

- Avoid silent bare `@unbounded` on `handle` in production DNA services (per the DNA standard, prefer `@bounded_by(...)` or per-iteration scratch helpers; where `@unbounded` is genuinely required, add an explicit bound-rationale comment). Place the fallback locus on the same `cooperative(pool = edge) where async_io` pool as `web`. Note (`hale #2528`): `std::http::Server` currently writes `Response.body` even on `HEAD` requests, so send head-only `HEAD` responses via `takeover_raw: true` (see `hale doc std::http::Response`).

## 4. MCP Server (`mcp::Rpc`) & Custom `BearerSource`

`mcp::Rpc` serves any declarative `api` as a Streamable HTTP JSON-RPC 2.0 MCP server (`POST /mcp` for `tools/list` and `tools/call`; `GET`/`DELETE` return `405`; negotiates protocol version `2025-06-18`; tools are auto-named **`Member__fn`**, with `::` replaced by `__`). Optional fields: `origins:` (enforces HTTP `Origin` allow-list for browser clients) and `max_request_bytes:`:

```hale
// `mcp::Rpc` requires `principals:` and has NO `anonymous:` field!
// `std::api::NoBearer` rejects every `/mcp` request with 401, so declare a small BearerSource:
locus DevBearer {
    params { token: String = "dev-token"; }

    fn principal(token: String) -> std::api::Principal {
        if len(self.token) > 0 && token == self.token {
            return std::api::Principal { mode: "bearer", name: "dev" };
        }
        return std::api::Principal { mode: "bearer", name: "" };
    }

    fn refused() -> String {
        return "invalid bearer token";
    }
}

// Inside `main locus` params (after `jobs` and `bearer`):
mcp: api::Exposure = api::serve(
    JobsApi,
    mcp::Rpc { bind: "127.0.0.1:8097", principals: self.bearer },
    as: "mcp",
    receivers: { JobService: self.jobs },
    bound: 64,
    on_full: refuse,
);
```

## 5. Unix Domain Socket RPC (`unix::Rpc`)

`unix::Rpc` serves a declarative `api` as line-delimited JSON over a Unix stream socket, authenticating callers from kernel peer credentials:

```hale
admin: api::Exposure = api::serve(
    AdminApi,
    unix::Rpc { path: "/tmp/app-admin.sock" },   // field is `path:`, NOT `bind:`! NO `principals:`!
    as: "admin",
    receivers: { JobService: self.jobs },
    bound: 64,
    on_full: refuse,
);
```

- Stale socket files are replaced automatically at `birth()`.
- Place `mcp` and `admin` exposures on `cooperative(pool = edge) where async_io;`.
- **Wire frame (line-delimited JSON):** send `{"call":"Member::fn","payload":{...}}` (or `{"describe":true}` to inspect exposure/members; optional `"id"` echoed back). Replies include `{"ok":true,"value":...,"caller":{"mode":"unix","uid":...,"gid":...,"pid":...}}`.

## 6. Wiring Checklist for Multi-Surface `main locus` Entrypoints

1. **`params` order is strict (defaults evaluate top-to-bottom):**
   - Bus subscribers **before** publishers.
   - `bearer` **before** any `ws::Hub` / `http::Rest` / `mcp::Rpc` reading `self.bearer`.
   - Receiver loci (`jobs`) **before** every `api::serve(...)` exposure binding them.
2. **`receivers:` matches by nominal type:** If `api PulseApi` lives in `core/` and names `core::JobService`, `receivers: { JobService: self.jobs }` requires an instance of `core::JobService` — a locally declared wrapper locus needs its own `api` block.
3. **`claims` pitfalls:**
   - Never declare a local claim with the same name as an adopted constitution claim.
   - `forbid reaches(a, b) avoiding gate_g` requires `gate_g` to be **disjoint** from both `a` and `b`.
4. **Inspect wired surfaces at runtime:** send `{"describe":true}\n` over a `unix::Rpc` socket or `POST /mcp` with `tools/list` to inspect live exposure members, or export the static model with `hale check ./app --dump-topology`.
