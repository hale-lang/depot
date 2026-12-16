# Language Features & Operational Stdlib (`Hale 0.46.0`)

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [architecture-and-laws.md](architecture-and-laws.md) · [units-and-strong-types.md](units-and-strong-types.md) · [systems-and-secrets.md](systems-and-secrets.md) · [pond-ecosystem.md](pond-ecosystem.md) · [testing-and-tools.md](testing-and-tools.md)

Focused reference for Hale language constructs (`interface`, numeric widths/conversions, `Drain<T>` batch bus, `@ffi("c")`) and day-to-day operational `std::` modules (`std::log`, `std::cli`, `std::metrics`, `std::io::tls`). Query exact signatures anytime with `Toolchain::doc` (`hale doc std::<ns>`).

---

## 1. Structural Interfaces (`interface`)

Hale uses **structural** interfaces — any `locus` declaring the exact same method set satisfies the interface automatically without an `implements` clause. Use interfaces at vertical child-locus boundaries (`params { store: db::DbDriver; }`, `std::http::Handler`, `std::api::BearerSource`, custom bus adapters):

```hale
interface DbDriver {
    fn backend() -> String;
    fn open() -> Status;
    fn close();
    fn exec(sql: String) -> ExecResult;
    fn query_one(sql: String) -> Row;
}

locus Refstore {
    params { store: DbDriver; }   // accepts PgConn, SqliteDb, or in-memory fake!
}
```

- **Non-fallible signatures:** `interface` methods cannot declare `fallible(...)` on the interface signature itself — carry failure in the returned record (`Status { ok: Bool; err: DbError; }`, `Result`, etc.).
- **Concrete defaults:** If a `locus` param has an `interface` type and no default, callers inject a concrete implementation at construction (`Refstore { store: MemDriver { } }`).

---

## 2. Numeric Widths, `Float` ↔ `Int`, and `Decimal`

- **Integer types:** Default to `Int` (signed 64-bit) — wrapped in `distinct`, `quantity`, or `{ range: ... }` for domain values. Fixed-width types (`U8`, `U16`, `U32`, `U64`, `I8`, `I16`, `I32`, `I64`) exist for wire protocols, binary framing, and unsigned counters (`type Offset = distinct U64;`).
- **`Float` ↔ `Int` (`std::math`):** Hale does not implicitly coerce `Int` and `Float`. Convert explicitly:
  - `std::math::int_to_float(n: Int) -> Float`
  - `std::math::float_to_int(x: Float) -> Int`
  - `std::math::round(x: Float) -> Int` · `std::math::trunc(x: Float) -> Int`
  - `std::math::floor(x)` / `ceil(x)` / `sqrt(x)` / `pow(x, y)` / `log(x)` / `exp(x)` / `is_nan(x)` (all return `Float` except `is_nan -> Bool`).
- **Exact money / fixed-scale (`std::decimal`):** Never use `Float` for money or billing totals! Use `Decimal` (literal `42.50d`) or integer `quantity` units:
  - `std::decimal::from_int(n: Int) -> Decimal`
  - `std::decimal::from_float(x: Float) -> Decimal fallible(ParseError)`
  - `std::decimal::to_float(d: Decimal) -> Float`
  - `std::decimal::format(d: Decimal, scale: Int) -> String`

---

## 3. High-Throughput Batch Bus (`Drain<T>`)

On `shm_ring` bus bindings, select **batch / zero-copy drain dispatch** by giving the subscriber handler a `Drain<T>` parameter (using the exact same `subscribe Topic as on_batch;` declaration):

```hale
locus Consumer {
    bus { subscribe Tick as on_batch; }

    @unbounded
    fn on_batch(feed: Drain<Tick>) {
        for t in feed {
            // `t` reads zero-copy straight out of the shared-memory ring slot;
            // consumer cursor advances once per batch!
        }
    }
}
```

- **Hard `0.45+` compiler rules for `Drain<T>`:**
  - Valid **only** on a topic carried by a `shm_ring` binding (refused on `unix(...)` / in-process / custom adapters, and not yet supported on `layout:` foreign rings).
  - **Never `let`-bind a `Drain<T>`** — it may appear ONLY as the handler parameter and directly as the iterable of `for t in feed`.
  - **Never name any `type` or `locus` starting with `Drain_`** (reserved by the compiler's internal mangling of `Drain<T>`).
  - Runs on the ring's dedicated reader thread (NOT the cooperative scheduler) — keep handler state thread-safe.

---

## 4. C FFI (`@ffi("c")` & `hale.toml [ffi]`)

Wrap native C libraries via top-level `@ffi("c")` extern declarations paired with a sibling `hale.toml [ffi]` section (the pattern used by `vendor/pond/sqlite` and `vendor/pond/pq`):

```hale
// ffi.hl — top-level free fns ONLY; NEVER fallible, NEVER generic!
@ffi("c") fn mylib_open(path: String) -> Int;    // C pointers cross as Int (int64 addr)
@ffi("c") fn mylib_errmsg(h: Int) -> String;     // const char * return
@ffi("c") fn mylib_close(h: Int);
```

```toml
# Sibling hale.toml in the seed declaring `@ffi("c")`
[ffi]
csrc = ["glue.c"]
link = ["sqlite3"]
```

- **CRITICAL — clone returned C strings immediately:** A `String` returned from `@ffi("c")` points directly at C-owned memory (which may be invalidated by the next C call). Copy it into Hale's arena immediately via `std::str::clone(mylib_errmsg(h))`.
- **Direct-import rule:** `[ffi]` auto-pickup scans only the entry seed's direct imports — if library A wraps FFI library B, end applications must import B directly too.

---

## 5. Operational Stdlib Recipes

### 5.1 Structured Bus Logging (`std::log`)
`std::log::Logger` publishes `std::log::LogEvent` onto `log.<path>` subjects; sinks subscribe to `log.**`. **Instantiate a sink FIRST** (before any `Logger` fires at `birth`!):

```hale
main locus App {
    params {
        // Sinks: StdoutSink (minimal), ConsoleSink (color/TTY), FileSink (rotating)
        sink: std::log::ConsoleSink = std::log::ConsoleSink { color: true, show_time: true, min_severity: 1 };
        log: std::log::Logger = std::log::Logger { name: "app", parent_path: "", full_path: "app", min_severity: 1 };
    }
}
```
- Levels: `1=INFO`, `2=WARN`, `3=ERROR`, `4=DEBUG`, `5=TRACE`.
- Methods: `self.log.info("ready")`, `self.log.warn_kv("slow", std::log::kv("ms", to_string(ms)) + " " + std::log::kv("path", p))`.
- `FileSink` rotates `path` → `path.1` → … → `path.<keep_files>` atomically when `max_size_bytes` is exceeded.

### 5.2 Layered Config Resolution (`std::cli::Resolver`)
CLI flags beat environment variables, which beat defaults:

```hale
let cfg = std::cli::Resolver { env_prefix: "DEPOT_", argv_keys: "" };
let addr = cfg.get("bind", "127.0.0.1:8095");
let port = cfg.get_int("port", 8095);
```
*(For simple single-env-var lookups in `fn main()`, `std::env::var("DEPOT_PORT")` is also fine.)*

### 5.3 Prometheus Metrics (`std::metrics`)
Register handles once at boot and call `inc()` / `set()` / `observe()` on the hot path; serve `/metrics` directly via `std::metrics::Endpoint` (a ready-made `std::http::Handler` emitting `text/plain; version=0.0.4`):

```hale
let reg = std::metrics::Registry { namespace: "depot" };
let reqs = std::metrics::counter(reg, "http_requests_total", std::metrics::labels_one("route", "/api"));
let inflight = std::metrics::gauge(reg, "inflight", std::metrics::labels_empty());
let lat = std::metrics::histogram(reg, "latency_seconds", "0.005 0.01 0.05 0.25 1.0", std::metrics::labels_two("svc", "gw", "op", "put"));
reqs.inc();
inflight.set(1.0);
lat.observe(0.012);
// Scrape text: `reg.render()` or mount `std::metrics::Endpoint { registry: reg }` on a Server!
```
- Label helpers: `labels_empty()`, `labels_one(k, v)`, `labels_two(k1, v1, k2, v2)`, `labels_append(l, k, v)`. Never hand-format `Labels.kv`.

### 5.4 Direct TLS Sockets (`std::io::tls`)
For HTTPS, prefer `std::http::request` (with `ca_file:` for private CAs). For non-HTTP TLS protocols (custom wire protocols, NATS over TLS, STARTTLS):
- `let fd = std::io::tls::connect(host, port) or ...;` (or `connect_within(host, port, 5s)`)
- `let tls_fd = std::io::tls::upgrade(tcp_fd, server_name, verify_peer) or ...;`
- `std::io::tls::send_bytes(fd, buf)` · `std::io::tls::recv_bytes(fd, max_n)` · `std::io::tls::recv_into(fd, builder, max_n)` · `std::io::tls::close(fd)`
- Inspect peer: `std::io::tls::peer_cert_sha256(fd)` · `std::io::tls::alpn_selected(fd)` · socket opts `set_nodelay` / `set_recv_timeout` / `set_send_timeout`.

### 5.5 Other Built-In `std::` Modules (`hale doc --stdlib`)
| Namespace | Purpose (run `hale doc std::<ns>` for exact signatures) |
|---|---|
| `std::yaml`, `std::toml`, `std::csv` | Structured config/tabular parsing |
| `std::tar`, `std::compress` | Archive & gzip/zstd compression |
| `std::rand` | CSPRNG bytes, integers, UUIDs |
| `std::crypto`, `std::crypto::aead`, `std::crypto::ed25519`, `std::crypto::pq` | SHA-2, HMAC, ChaCha20/AES-GCM, Ed25519, ML-KEM/ML-DSA |
| `std::signal`, `std::net`, `std::io::udp`, `std::io::unix` | OS signals, low-level sockets |
