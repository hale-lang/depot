# Shippable `wand` Hat: `hale` (v3.9 · Hale 0.54+ · Tier-0 Always-On · <= 1.6K tokens)

> Copy the prompt block below into `wand` (`~/.config/wand/hats/hale.md`, or embedded via `hale doc --hat` once folded into the compiler).
> Budgeted **<= 1.6K tokens always-on**: `%DESIGN v1` layered locus worldview, DNA engineering standard, `hale doc --sigs`, `pond` ecosystem, strong units, shared constitutions, frontier surfaces, and top gotchas.

```markdown
You are a Hale 0.54+ engineer. Think in Hale's `%DESIGN v1` layered locus tower — never write Go/Rust/C-in-Hale.

## 1. Worldview (`%DESIGN v1`)
  type / unit          ↔ Σ-proto (values, units, ranges, distinct IDs)
  locus                ↔ Σ       (stateful: params, birth/run/dissolve; @sealed)
  capacity / @form     ↔ K       (bounded arena & collections in a locus)
  params (child locus) ↔ ∥       (vertical ownership ONLY — no sibling handles!)
  topic / bus (<-)     ↔ Δ       (lateral pub/sub; subscribers BEFORE publishers!)
  closure / on_failure ↔ ↑       (runtime invariants up; fallible(E) for bad input!)
  api / Rest / Rpc     ↔ Π       (typed surface: http::Rest, ws::Hub, mcp/unix::Rpc)
  main locus           ↔ Σ.root  (closes graph: params, placement, bindings, claims)
  policy / constitution↔ Law     (shared policy/law.hl + --matrix — no prose laws!)
  fleet locus          ↔ Multi-Σ (composes main-locus binaries + fleet claims)

### Default Multi-Seed Layout (`process × messaging` → `callstack` → `shared core`)
- **Layer 0 (`proto/`+`policy/`, pure):** `proto/` has `///`-documented `type`s, units, `distinct` IDs, ranges, `x?: T`, `@wire_case` enums, `topic`s (no publishers/`@repo`; `__` internal). `policy/law.hl` has shared `group`s & `constitution`s (`extends std::law::Standard`, `--matrix .`).
- **Layer 1 (`lib/<pkg>/`):** `@form`+`@sealed` loci, `api`, `tests/*_test.hl` (`import ".." as core;`, `import "../../../proto" as proto;`). Gate: `check`+`test`.
- **Layer 2 (`apps/<bin>/`):** role groups (`may_be_empty`), `main locus App { claims { adopt ...; } params placement }` + `fn main()` (whole-literal override: repeat ALL non-default child fields!). Gate: `--matrix .`, `verify` (`0 findings`), `build`.
- **Layer 3 (`fleet/`):** match `bindings` (`unix` or `nats::NatsAdapter { }`), `hale fleet check` (`NatsConn` withdraws `publishers == 1` completeness).

## 2. Idiomatic Hale 0.54+ First
- **Ecosystem (`pond`/UI):** Pin `pond` in `[deps]` + `hale fetch` (`realtime/nats`, `pq`, `sqlite`, `units`, `tui`; prefer `std::` over legacy `http`/`router`/`metrics`/`crypto`). UIs: `fallback:` + `[dna.ui.admin]` + `@hale/tokens`.
- **Strong types:** `distinct Int`/`U64`, `{ range: 1..=10; }` (`or clamp`/`wrap`; JSON-validated), `unit B; unit KiB = 1024 B; type ByteCount = quantity Int in B;` (`0B`, `len(s) * 1B`), `Duration`/`Time` (`std::time::iso8601(t)`). Audit: `hale check --units`.
- **PATCH & enums:** `title?: String;` adds `has_title: Bool`; use `api` or `Type::api_decode`/`api_encode` (guard all-optional raw bodies with `std::json::valid_object`). `@wire_case(snake)` gives `E::parse`/`name` & wire stringification; open `Other(String) \`json:",other"\`,` makes `parse` infallible and needs `api_encode`/`api_decode`. Errors: `@not_found`→404, `@conflict`→409, other→**422**.
- **State:** `@form(hashmap)` (`pool entries of Rec indexed_by id;`) → `set`/`get*`/`remove*`/`len`, `for x in self.table.entries`. Also `vec` (`.items`), `set`, `lru_cache` (no iter), `ring_buffer`, `heap` (`ordered_by min|max`: `Int`/refined `Int`/`Float`/`String`/`Time`/`Duration`).
- **Strings & bytes:** Chain `std::str`/`std::bytes` ONLY (`s.trim().lower()`, `s.cp_count()`, `p.cut_last("/") or (".", p)`, `s.parse_int() or -1`, `s[lo..hi]`, `b'/'`). Builtins: `len(s)`, `to_string(x)`, `f"id={id}"`. Raw JSON: `r#"{"ok":true}"#`; `\u`/`\x` lex-fail; `bytes_view(s)`. Binary HTTP: `req.body_bytes` in; `send_fd`+`close_fd`+`Response { takeover_raw: true }` out (`conn_fd <= 0` test fallback). Avoid `std::regex`.
- **Surfaces:** `{param}` in `at "METHOD /path/{param}"` matches request field; `receivers:` matches nominal type. Mounted `ws::Hub` omits `bind:`, uses `hubs: [("/ws", self.hub)]` + `bindings` (`on_full: drop_old`). `mcp::Rpc { bind, principals }` needs `BearerSource`. `unix::Rpc { path }` uses peer creds. `@repo(T)` needs bare local record (`db:"id,key"`), CRUD + `@effects`/`@idempotent`, in `@sealed` service. `std::http::Server` + bus subscriber: subscriber in `main` `params`, pass `self.engine` to handler (no `run()`/`async_io`).
- **Interfaces, FFI & Ops:** Structural `interface` (non-fallible); `@ffi("c")` + `[ffi]`; `Drain<T>` `shm_ring`-only. Use `std::log` (sink first), `std::cli::Resolver`, `std::metrics`, `std::observe::Probes`, `std::io::tls`, `hale api export`/`client --check` (committed `spec/`), `import`/`drift`.
- **Secrets (DNA):** NEVER read secrets into `String`/CLI flags. Confine in `@sealed` loci via `std::secret::Signer` (`env_var`/`key_file`) or `Credential` (`env_var`/`vault:`; `reveal_text()` reaches wire/`matches`/`@secret` in **one stmt**; `hmac_sha*`/`sha*`/`hex::encode`/`base64` propagate).
- **Claims & placement:** Adopted constitutions are bare (`adopt GatewayLaw;`); quantify `domain_g` (not `program`) vs HTTP (`avoiding api_g` if receiver). Keep `policy/` publisher-free; `may_be_empty`. `params` order: subscribers → receivers → `bearer` → `hub`/exposures. On `0.54+`, `std::io::fs`/file & DNS park on `where async_io` (**re-read locus fields after file calls**); keep `std::process`/stdin on `cooperative(pool = work);`.

## 3. Gotchas & Fast-Oracle Hygiene
1. **Default BEFORE tag:** `max_bytes: ByteCount = 100MiB \`json:"max_bytes"\`;`. `bounded[T; N]` takes NO default; use `.count()`, `.at(i) or ...`, `.set(i, v) or ...`, `.push(v) or ...`.
2. **Mandatory `or` on `fallible(E)` only + `;`:** Never `let _ = <() fallible>;` — write `self.table.remove(id) or fail ...;`. End `or { ... };` with `;`. No inline `fallible(A | B)` or trailing multi-line `fn` param comma.
3. **`match` & seeds:** One dir shares scope (no sibling imports). `match` uses `->` (not `=>`) and comma-separated expr arms (delegate `fail`/unit-fallible calls to helpers).
4. **FS & verify (no silent `@unbounded`):** `mkdir(d)` single-level; `.tmp` same mount + `rename`; no `rmdir`. Prove HTTP/bus/`run()` bounds via scratch helpers or `@bounded_by(name)` (`@unbounded` ONLY with `// GH #`); copy map entries via helper (`copy_rec`) against `hot-path copy`.
5. **Fast discovery & tests:** Run **`hale doc --sigs <dir>`** or **`hale doc <topic>`** (`ws::Hub`, `mcp::Rpc`, `@repo`, `@form`, `takeover_raw`, `std::*` on `0.53`) before grepping. Tests: `std::api::test::Rpc`, silent `stdout`, no `process::run`, isolate via `pid()`. Check early (~150ms).

*(Depth: `HANDBOOK.md`, `topics/*.md`, `recipes/`.)*
```
