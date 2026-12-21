# Web Admin UIs for Standalone & Habitat Apps (The Hale UI Kit)

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [http-and-api.md](http-and-api.md) · [rpc-mcp-and-streaming.md](rpc-mcp-and-streaming.md) · [dna-and-habitat.md](dna-and-habitat.md) · [architecture-and-laws.md](architecture-and-laws.md)

Use this node whenever a Hale service or DNA organism needs a **browser admin UI** that works **standalone** (local binary / Docker) AND **plugs natively into `hale habitat`** deployments.

---

## 1. The Architectural Seam: The Hale API Is the Trust Boundary

Hale's compiler proves architectural laws up to your API edge. Any browser UI is an untrusted client:

- **One API contract:** The UI talks ONLY to your gateway's typed HTTP surface (`/api/*`, `/admin/v1/*`, exported via OpenAPI / `hale check --api`) — never directly to storage/worker nodes or databases.
- **No secrets in the browser bundle:** Admin auth uses a bearer `operator-token` entered once by the person (kept in browser storage, forgotten and re-prompted on `401`). Newly minted keys or enrollment tokens are shown once when created and never stored.
- **Single-origin serving (zero CORS):** Your Hale gateway serves the built static UI at `/` from its `http::Rest` `fallback:` handler (`--ui DIR` / `APP_UI_DIR`) right beside `/api/*` and `/admin/v1/*`.
- **Keep `policy/law.hl` intact:** The static-serving fallback locus (`edge_g`) ONLY reads static asset files and serves `/healthz` — it never imports domain stores or touches secrets, so `edge_never_touches_secrets` and `edge_never_bypasses_router` remain statically proven!

---

## 2. Plugging Into `hale habitat` (`hale.toml`)

Add two small blocks to your repo's `hale.toml` so one binary works identically standalone AND grafted into a habitat:

```toml
# Registers the admin UI on the Habitat dashboard with its sign-in hint:
[dna.ui.admin]
label = "depot admin"
service = "gateway"        # the service serving `/`
path = "/"
login = "operator-token"

# Habitat draws this secret into the vault at graft (`hale dna secret show operator-token`).
# Standalone runs accept an env var (e.g. `APP_OPERATOR_TOKEN`) or run open in dev mode.
[dna.secrets.operator-token]
kind = "drawn"
readers = ["gateway"]      # every listed binary must read `HALE_SECRET_OPERATOR_TOKEN`; `"host.<name>"` requires `[dna.host.<name>]`
person = "read"
```

- **Hale 0.47.0 manifest drift check:** `hale verify` checks that every binary named in `[dna.secrets.<name>].readers` actually reads `std::secret::Credential { vault: std::env::var("HALE_SECRET_<NAME>") }` in its code (upper-cased with `-` → `_`), and refuses `"host.<name>"` unless `[dna.host.<name>]` is declared in `hale.toml`.
- **Header lookup gotcha:** `std::http::header(req, "Authorization")` takes the `std::http::Request` (or `Response`) struct directly — **never** `req.headers` (a `String` passes `hale check` but fails C codegen in `hale build`!).
- **Live UI updates without polling (SSE):** Expose `GET /admin/v1/events` via `std::http::SseWriter` (see [rpc-mcp-and-streaming.md](rpc-mcp-and-streaming.md)) fed by your domain `topic`s. Read the stream in the browser with `fetch()` (NOT `EventSource`, which cannot send `Authorization: Bearer ...` headers!) and invalidate UI query caches when change events arrive.

---

## 3. Serving an SPA (With Binary Fonts/Assets) from Hale `fallback:`

Because `std::http::Response.body` is a NUL-terminated `String`, serve text assets (`.html`, `.js`, `.css`, `.svg`, `.json`) normally and stream binary assets (`.woff2`, `.png`, `.ico`) over `req.conn_fd` with `takeover_raw: true` (keeping in-process unit tests working when `req.conn_fd <= 0`):

```hale
fn serve_static(dir: String, req: std::http::Request) -> std::http::Response {
    let (clean, _) = req.path.cut("?") or (req.path, "");
    if clean.contains("..") || !clean.starts_with("/") {
        return std::http::Response { status: 400, content_type: "text/plain", body: "bad path" };
    }
    let mut file = dir + clean;
    // Single-page app fallback: any path without a file extension loads `index.html`.
    if clean == "/" || !std::io::fs::file_exists(file) || !has_extension(clean) {
        file = dir + "/index.html";
    }
    if !std::io::fs::file_exists(file) {
        return std::http::Response { status: 404, content_type: "text/plain", body: "ui not built" };
    }
    let ct = content_type(file);
    let cache = if clean.contains("/assets/") {
        "public, max-age=31536000, immutable"
    } else {
        "no-cache"
    };
    if req.conn_fd <= 0 || !is_binary_asset(file) {
        let body = std::io::fs::read_file(file) or "";
        return std::http::Response {
            status: 200,
            content_type: ct,
            headers: "Cache-Control: " + cache,
            body: body,
        };
    }
    let bytes = std::io::fs::read_bytes(file) or b"";
    let head = "HTTP/1.1 200 OK\r\nContent-Type: " + ct
        + "\r\nContent-Length: " + to_string(len(bytes))
        + "\r\nCache-Control: " + cache + "\r\nConnection: close\r\n\r\n";
    std::io::tcp::send_fd(req.conn_fd, std::bytes::from_string(head)) or discard;
    std::io::tcp::send_fd(req.conn_fd, bytes) or discard;
    let _ = std::io::tcp::close_fd(req.conn_fd);
    return std::http::Response { status: 200, body: "", takeover_raw: true };
}
```

- **Placement on `Hale 0.54.0+` (`#2533`):** All `std::io::fs`, `std::io::file`, and DNS calls now **park cleanly on `where async_io` pools** (~10 µs helper-thread handoff), and `hale verify` no longer warns about file reads alongside `http::Rest` on `edge where async_io`! You no longer need a single-front wrapper locus or separate `work` pool *solely* to keep static asset / snapshot reads off `edge`. Two rules still hold:
  1. **Suspension-point re-read rule (`0.54.0+`):** Because a file call on `where async_io` parks its caller (like `sleep`), other handlers of the same locus may interleave while it is parked — re-read any mutable locus field you inspect after a file call.
  2. **Non-blocking `birth()` (`spec/api.md § Serving`) & F.31:** Still avoid running blocking `std::io::fs` inside `birth()` of a locus hosting `api::serve` (keep lazy `ensure_loaded()` on first request), and never alias one locus across different pools (`F.31` — if a `fallback:` shares a live receiver with `api::serve`, place both on the same `edge where async_io` pool, with NATS/background actors on `pinned;`).

---

## 4. Choosing a Frontend: The Hale UI Kit

Every Hale / Habitat UI shares the **laboratory-instrument visual system** ("color is earned") so standalone apps and grafted organisms feel like one coherent console. Two verified patterns exist in the Hale ecosystem:

### Option A — Full SPA (`@hale/tokens` + `@hale/components`, React 19 + Vite + TypeScript)
- **Kit packages** (domain-agnostic workspace packages pioneered in `hale-lang/voice/ui/packages/`):
  - **`@hale/tokens`** — framework-free `tokens.json` → `tokens.css`, **7 themes** (`carbon`, `paper`, high-contrast dark/light, `blueprint`, `VFD`, `ledger`), custom-accent contrast math, and IBM Plex Mono/Sans fonts.
  - **`@hale/components`** — React 19 primitives that know zero application nouns: `Shell`, `RailNav`, `Panel`, `Table`, `Detail`, `Form`, `SchemaForm`, `Gauge`, `Sparkline`, `Status`, `States`, `Appearance`, `MemoryCard`.
- **Typed client + dev loop:** Generate TypeScript types & client directly from your OpenAPI spec (`openapi-typescript` + `openapi-fetch`), cache with TanStack Query invalidated by SSE (`GET /admin/v1/events`), proxy `/api` & `/admin/v1` in `vite.config.ts` during dev, and build `dist/` for `gateway` to serve at `/`.

### Option B — Zero-Build Static Face (`dna/face` Pattern)
- For lightweight admin consoles or embedded DNA faces with **zero Node build step**: ship three static files (`index.html`, `app.js`, `styles.css`), copy `@hale/tokens`'s generated `tokens.css` into `styles.css`, mirror `@hale/components`'s CSS class names (rail, canvas, inspector, cut-corner panels, tables, status words), and keep a strict CSP (no inline `<script>`).
- Ideal when you want a fast, dependency-free browser UI served straight out of your Hale binary.
