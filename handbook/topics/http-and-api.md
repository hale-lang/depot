# HTTP Servers & Declarative `api` Surfaces

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [data-and-codecs.md](data-and-codecs.md) · [systems-and-secrets.md](systems-and-secrets.md) · [loci-and-packages.md](loci-and-packages.md) · [pond-ecosystem.md](pond-ecosystem.md) · [web-ui-and-habitat-face.md](web-ui-and-habitat-face.md) · [recipes/crud/main.hl](../recipes/crud/main.hl) · [recipes/rest_api/main.hl](../recipes/rest_api/main.hl)

Choose the right HTTP abstraction for your task:

1. **`api` surface + `http::Rest`** — best when you want declarative routes (`at "PATCH /api/cards/{id}"`), automatic path + query + JSON body decoding, automatic `405` / `400` / `404` / `409` status mapping, OpenAPI/MCP export, and an optional `fallback:` handler for static assets on the same port.
2. **`std::http::Server` + handler `locus`** — best for lightweight HTTP services where you want full control over exact error JSON bodies (`{"error":"..."}`), custom routes/aliases (e.g. `PUT` alias of `PATCH`), static asset serving, AND trivial direct in-process unit testing (`api.handle(std::http::Request { ... })`) without `main locus`.

---

## Option A: Declarative `api` Surface + `http::Rest`

See the full compiler-checked example in [recipes/rest_api/main.hl](../recipes/rest_api/main.hl).

```hale
type NoteError = enum {
    @not_found NotFound(String),    // -> HTTP 404
    @conflict Conflict(String),     // -> HTTP 409
    Invalid(String),                // -> HTTP 422
};

api NotesApi {
    rpc Notes::list at "GET /api/notes";
    rpc Notes::create at "POST /api/notes" status: 201;
    rpc Notes::get at "GET /api/notes/{id}";
    rpc Notes::patch at "PATCH /api/notes/{id}";
    rpc Notes::remove at "DELETE /api/notes/{id}" status: 204;
}
```

- **Zero-arg `GET` RPCs:** `GET` methods with no path/query params can take zero parameters directly (`fn list() -> NoteList`) — no dummy `Empty` request parameter needed!
- **Route param ⇄ request field law (CRITICAL):** Every `{param}` in an `at "..."` route MUST name a field on that RPC's request record (`error: the parameter {name} names no field of its request`). When a spec locks a route like `GET /api/buckets/{name}/objects`, adapt the RPC's request record rather than changing the route:
  ```hale
  fn list_objects(req: proto::BucketKey) -> proto::ObjectList {     // BucketKey has `name`
      return self.catalog.list_objects(proto::ObjectKeyReq { bucket: req.name, key: "" });
  }
  ```
- **Request assembly:** `http::Rest` automatically fills request struct fields from `{path}` params, `?query` params, and JSON body fields (including `x?: T` optional PATCH fields!).
- **Automatic HTTP behavior:** `405 Method Not Allowed` with `Allow` header on wrong method, `404` on unknown path, `415` on non-JSON write bodies, `204` omits body, `HEAD` runs `GET`.
- **Static assets / probes on the same port (`fallback:`):** pass a `std::http::Handler` param field (`fallback: self.front`) placed on the **same `async_io` pool** as `web`. Unmatched paths reach `fallback`; paths claimed by `api` rows never do. Keep `fallback:` strictly to non-RPC HTTP routes (`/healthz`, `/metrics`, static SPA UI, raw streams) — put JSON admin endpoints on `api` with `requires: [admin]` instead!
- **Declarative role guards (`role`, `requires: [admin]`, `std::api::RoleSource`, `[environments.<env>.roles]`):**
  Never hand-route bearer-gated JSON admin endpoints in `fallback:`! Declare `role admin;` beside your `api`, attach `requires: [admin]` to admin rows (and `ws::Hub` `bindings`), implement a `@sealed` `std::api::RoleSource` (`fn holds(p: std::api::Principal, r: String) -> Bool`), and wire `principals:` + `roles:` + `anonymous: "public"` on `http::Rest` (plus `[environments.<env>.roles]` with `admin = []` in `hale.toml` when no OS uid/gid holds the role):
  ```hale
  /// An operator holding the admin bearer token.
  role admin;

  api DepotApi {
      rpc StorageRouter::stats at "GET /api/stats";                                  // public (anonymous ok)
      rpc StorageRouter::admin_status_snapshot at "GET /admin/v1/status" requires: [admin];
  }

  @sealed
  locus AdminRoles {
      params { open_dev: Bool = false; }
      fn holds(p: std::api::Principal, r: String) -> Bool {
          if r != "admin" { return false; }
          return self.open_dev || p.name == "operator";
      }
  }
  // http::Rest { bind: ..., codec: json, principals: self.op_auth, roles: self.grants, anonymous: "public", fallback: self.fallback, hubs: [("/admin/v1/ws", self.hub)] }
  // Refusals: missing bearer on a `requires: [admin]` row -> HTTP 403; invalid bearer -> HTTP 401.
  // Use `std::api::NoBearer` ONLY when a surface has zero bearer-authenticated routes.
  ```
- **`http::Rest` error status & JSON body table:**

  | Error Variant Annotation | HTTP Status | Serialized Wire Body |
  |---|---:|---|
  | `@not_found NotFound(String)` | `404` | `{"NotFound":"<msg>"}` |
  | `@conflict Conflict(String)` | `409` | `{"Conflict":"<msg>"}` |
  | Any unannotated variant (`Invalid`, `QuotaExceeded`, `BackendDown`, …) | **`422`** *(not `400`!)* | `{"Invalid":"<msg>"}` |
  | Malformed JSON / wrong content-type / codec refusal | `400` / `415` | `{"refusal": ...}` |

  If a frontend/spec requires exact custom error JSON like `{"error":"<msg>"}` and HTTP `400` on domain validation errors, use Option B (`std::http::Server`) with `Type::api_decode` / `Type::api_encode`!

---

## Option B: `std::http::Server` + Handler `locus` (With `Type::api_decode`)

See the full tested example in [recipes/crud/main.hl](../recipes/crud/main.hl).

```hale
locus Api {
    params { store: TaskStore = TaskStore { }; }

    fn handle(req: std::http::Request) -> std::http::Response {
        let ctx = std::http::build_context(req);
        if std::http::is_route(ctx, "POST", "/api/tasks") {
            let body = CreateTask::api_decode(req.body) or {
                return error_response(400, f"invalid json: {err.field}");
            };
            let task = self.store.create(body) or { return error_response(err); };
            return std::http::Response {
                status: 201, content_type: "application/json", body: Task::api_encode(task),
            };
        }
        if std::http::is_route(ctx, "PATCH", "/api/tasks/:id") {
            // ALWAYS read path_param AFTER is_route returns true!
            let id = std::http::path_param(ctx.params, "id").parse_int() or -1;
            let patch = PatchTask::api_decode(req.body) or { ... };
            ...
        }
        return error_response(404, "not found");
    }
}

fn main() {
    let port = std::env::var("PORT").parse_int() or 8080;
    std::http::Server { port: port, handler: Api { } };
}
```

- **Request fields:** `req.method`, `req.path`, `req.body`, `req.body_bytes` (NOT `ctx.method` or `ctx.path`!). Since `0.43.0`, `std::http::Server` reads requests as bytes so binary bodies containing NUL bytes arrive whole in `req.body_bytes` (`req.body` is the String view up to the first NUL).
- **Path & query params:** `std::http::path_param(ctx.params, "id")` (ONLY **after** `is_route` matches!), `std::http::query_param(ctx.params, "q")`. **Short-circuit gotcha:** a subsequent `is_route(ctx, ...)` call that misses clears `ctx.params` captures — always combine `PATCH` and `PUT` with short-circuit `||`: `if std::http::is_route(ctx, "PATCH", "/api/cards/:id") || std::http::is_route(ctx, "PUT", "/api/cards/:id") { ... }`.
- **Response fields:** `std::http::Response { status: 200, content_type: "application/json", headers: "...", body: "..." }` (`content_type` defaults to `"text/plain"`).
- **Ephemeral test port (`0.45+`):** `std::http::Server { port: 0, ready_signal: true, ... }` lets the OS pick a free port and prints the bound `<host:port>` on its ready line (eliminates flaky port collisions in scripts/tests).
- **Direct in-process testing:** `let api = app::Api { ... }; let resp = api.handle(std::http::Request { method: "GET", path: "/api/tasks", body: "", conn_fd: -1 });` — zero sockets, runs in milliseconds!

### NUL-Safe Raw Binary Downloads (`takeover_raw: true`)
`std::http::Response.body` is a NUL-terminated `String`, so arbitrary binary payloads containing NUL bytes (`0x00`) must be written directly to `req.conn_fd` with `std::io::tcp::send_fd` + `close_fd`, returning `takeover_raw: true` (with a `req.conn_fd <= 0` fallback for socket-less unit tests):

```hale
fn blob_response(
    req: std::http::Request,
    content_type: String,
    etag: String,
    body: Bytes
) -> std::http::Response {
    if req.conn_fd <= 0 {
        return std::http::Response {
            status: 200,
            content_type: content_type,
            headers: "ETag: \"" + etag + "\"",
            body: std::str::from_bytes(body),
        };
    }
    let head = "HTTP/1.1 200 OK\r\nContent-Type: " + content_type
        + "\r\nContent-Length: " + to_string(len(body))
        + "\r\nETag: \"" + etag + "\"\r\nConnection: close\r\n\r\n";
    let frame = std::bytes::concat(std::bytes::from_string(head), body);
    std::io::tcp::send_fd(req.conn_fd, frame) or discard;
    let _ = std::io::tcp::close_fd(req.conn_fd);
    return std::http::Response { status: 0, body: "", takeover_raw: true };
}
```

### Co-Hosting `std::http::Server` + a `bus` Subscriber in One `main locus`
When a binary both serves raw binary HTTP via `std::http::Server` (e.g. a storage node doing blocking `std::io::fs`) AND subscribes to a cross-binary `bus` topic:
- Declare the subscriber locus (`engine`) directly in `main locus` `params`, pass `engine: self.engine` into the HTTP handler (`http`), and pass `handler: self.http` into `web: std::http::Server { port: self.port, handler: self.http }` — so the HTTP-visible instance **is** the exact bus-subscribed instance!
- Omit any manual `run()` loop (`std::http::Server`'s own `run()` keeps the process alive and yields to bus delivery) and omit `where async_io` placement (so blocking `std::io::fs` in the handler verifies with `0 findings`).

## Outbound HTTP Client

- Quick GET: `let resp = std::http::get(url) or ...;` (`std::str::from_bytes(resp.body)`).
- Full arbitrary requests (`std::http::request`, `ClientRequest`, `parse_url`, `header`, private CA `ca_file`, and secret-signed headers): see [systems-and-secrets.md](systems-and-secrets.md) or query `hale doc std::http::request`.
