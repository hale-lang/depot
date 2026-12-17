# The `pond` Ecosystem (`hale-lang/pond` Contrib Libraries)

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [architecture-and-laws.md](architecture-and-laws.md) · [http-and-api.md](http-and-api.md) · [systems-and-secrets.md](systems-and-secrets.md) · [units-and-strong-types.md](units-and-strong-types.md)

Before hand-rolling NATS, Postgres, SQLite, migrations, unit tables, WebSockets, TUI widgets, or LLM clients, check **`hale-lang/pond`** — Hale's official contrib library collection sitting between `std::` and app code.

---

## 1. Vendoring `pond` in `hale.toml`

Pin a specific commit SHA in `hale.toml` (never leave unpinned), run `hale fetch`, and import ONLY the libraries you need under `vendor/pond/`:

```toml
# hale.toml
[deps]
pond = { git = "https://github.com/hale-lang/pond", rev = "<commit-sha>" }
```

```sh
hale fetch
```

```hale
// Import only the libraries your seed needs:
import "vendor/pond/realtime/nats" as nats;
import "vendor/pond/pq" as pq;
import "vendor/pond/units" as units;
```

*(Because `vendor/` is skipped by `hale check --matrix .`, vendoring `pond` never interferes with your repository's entrypoint matrix.)*

---

## 2. Carrying Hale `bus` Topics Over NATS (`vendor/pond/realtime/nats`)

Hale's `bindings { }` block accepts `unix(...)`, `shm_ring(...)`, or a **capitalized custom adapter locus** (there is no bare `nats(...)` keyword). Use `pond/realtime/nats` (`NatsConn` + `NatsAdapter`) to route typed Hale `topic`s across hosts over NATS — with `AtLeastOnce` (default) or `Latest` delivery, `subject_prefix`, automatic reconnect backoff, and `on_failure` violation on unacknowledged outages:

```hale
import "vendor/pond/realtime/nats" as nats;

type Order { id: Int = 0; }
topic Orders { payload: Order; subject: "orders.new"; }
topic Fills  { payload: Order; subject: "orders.filled"; }

main locus App {
    params {
        conn: nats::NatsConn = nats::NatsConn {
            url: "nats://127.0.0.1:4222",
            subjects: "orders.filled",
        };
    }
    placement {
        conn: pinned;
    }
    bindings {
        Orders: nats::NatsAdapter { };                                       // AtLeastOnce
        // RouteWritten: nats::NatsAdapter { delivery: nats::Delivery::Latest };
    }
    bus {
        publish Orders;
        subscribe Fills as on_fill;
    }
    fn on_fill(o: Order) { /* ... */ }
    on_failure(c: nats::NatsConn, err: ClosureViolation) { /* inspect c.last_error */ }
}
```

- **Request-reply & JetStream:** `nats::NatsClient` provides core pub/sub, `nats::new_inbox()` for scatter-gather request-reply, JetStream streams/durable consumers (`js_stream_create_with`, `js_publish_headers`, `JsPuller`), and message headers (`Nats-Msg-Id`, `Nats-TTL`).
- **Broker-less unit tests:** Use **`nats::NatsFake`** (`params { nats: nats::NatsFake = nats::NatsFake { }; }`) to test NATS publish/subscribe/ack flows in milliseconds with zero live broker.
- **Fast API discovery (`hale 0.47.0+`):** Run `hale doc --sigs ./vendor/pond/realtime/nats` to get the full typed surface in one call instead of grepping `adapter.hl`/`client.hl`.

### 2.1 Four Real-World `NatsConn` Gotchas (`hale verify`, `fleet`, `fn main()`, & Laws)

1. **Whole-literal `NatsConn` override in `fn main()` (CRITICAL!):** Partial child-locus construction in `fn main()` replaces the `main locus` param default **whole** — passing `App { conn: nats::NatsConn { url: env_url } }` silently resets `name:`, `subjects:`, and `untyped:` back to `""`, dropping every NATS subscription at runtime! Always repeat every non-default field (`url:`, `name:`, `subjects:`, `untyped:`) inside `fn main()`.
2. **`hale verify` & dynamic `std::bus::__local_dispatch`:** Importing `vendor/pond/realtime/nats` enables dynamic inbound dispatch (`std::bus::__local_dispatch`), causing `hale verify` to treat every `topic` in the program's import closure as potentially published. If another binary shares `proto/` and intentionally never subscribes to node-local topics (e.g. `proto::BidRequested`), answer `hale verify` cleanly with a claim (`count subscribers(topic proto::BidRequested) >= 0;`) — the exact idiom used by `vendor/pond/realtime/nats/types.hl`.
3. **`hale fleet check` completeness withdrawal:** Because `NatsConn` dispatches dynamically, any replica hosting `NatsConn` withdraws static publisher-completeness at the fleet level — so `count publishers(topic T) == 1` across a fleet becomes `uncertified`. Enforce exact publisher counts on the publishing binary itself (or use `count publishers(topic T) >= 1;` / `require subscribes(some nd, topic T);` in `fleet/main.hl`).
4. **Gateway `Credential` vs `std::http::*` law:** `NatsClient` carries a `std::secret::Credential` whose stdlib vault helper calls pure `std::http::parse_url`. When a control-plane binary imports `nats`, define `group http_dial_g = { std::http::get, std::http::post, std::http::request, std::http::Client };` (or `avoiding` the secret gate) instead of blanket `std::http::*` so the law forbids real outbound HTTP dialing cleanly.

---

## 3. Active `pond` Library Catalog

| Library (`vendor/pond/...`) | Suggested alias | What it provides |
|---|---|---|
| `realtime/nats` | `nats` | NATS core + JetStream client, `NatsConn`/`NatsAdapter` `std::bus` transport, sealed creds, `NatsFake` |
| `pq` | `pq` | Pure-Hale Postgres driver (pgwire v3 over TCP) + connection pool; implements `db::DbDriver` |
| `sqlite` | `sqlite` | SQLite driver (`@ffi` over system `libsqlite3`, needs `libsqlite3-dev`) + `db::DbDriver` adapter |
| `db` | `db` | Backend-neutral `DbDriver` interface (`pq` and `sqlite` both satisfy it) |
| `migrations` | `migs` | Schema migration runner (`Migrator` on `db::DbDriver`: up/down/steps/goto/force, per-step txns) |
| `jobs` | `jobs` | Persistent background job queue + worker pool (SQLite-backed) |
| `units` | `units` / `q` | Exact physics, chemistry, engineering, and computing unit & quantity catalog |
| `websocket` | `ws` | RFC 6455 WebSocket client + server-side upgrade with ping/pong deadlines (for raw WS; use built-in `ws::Hub` for pub/sub hubs) |
| `sessions` | `sess` | HMAC-signed cookie sessions |
| `supervisor` | `sup` | Erlang-style restart strategies on `on_failure` |
| `tracing` | `trace` | Span tree mirroring the locus tower |
| `logfmt` | `logfmt` | `OtlpSink` (POSTs structured logs via `std::http`) — use `std::log` for file/console |
| `term` / `tui` | `term` / `tui` | Terminal control + Elm-shaped full-screen TUI runtime (keys/mouse/paste, cell-grid diff, widgets) |
| `subprocess` | `sub` | Fork/exec wrapper with pipes + timeout |
| `math/matrix` / `math/stats` | `mat` / `stats` | Dense matrix/linalg and mean/variance/quantile/online moments |
| `agent/{llm,tools,conversation,sandbox,embeddings}` | `llm`/`tools`/… | Anthropic/OpenAI SSE clients, tool registry, bounded conversation locus, sandbox, vector store |

---

## 4. Superseded by `std::` on Hale 0.45+ (Do NOT Vendor!)

Reach for `std::` directly instead of these legacy `pond` paths:

| Legacy `pond` path | Use in Hale 0.45+ instead |
|---|---|
| `http/client` | `std::http::request` / `std::http::Client` |
| `router` | `api` + `http::Rest` or `std::http::Router` |
| `metrics` | `std::metrics::Registry` + `std::metrics::Endpoint` |
| `logfmt` (file/console sinks) | `std::log::*` (keep `pond/logfmt` only for `OtlpSink`) |
| `crypto` | `std::crypto::*`, `std::hex::*`, `std::secret::Signer` / `Credential` |
| `_util/intfloat` | `std::math::{int_to_float, float_to_int, round, trunc}` |
