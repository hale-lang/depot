# Hale Agent Handbook (v3.9.4 · Hale 0.55+)

Read this root node first before writing any `.hl` code. It gives you **Hale's architectural worldview (`%DESIGN v1`)**, the **Idiomatic Hale First** decision table, the top instant-fail gotchas, and a compact knowledge graph — **read ONLY the 1–2 linked topic nodes (or recipe) relevant to your task**.

---

## 1. The Worldview: `%DESIGN v1` & The Layered Locus Tower

Hale is **not** "Go/Rust with `locus` instead of `struct`." Every idiomatic Hale program operationalizes a **recursive, bounded, vertically-owned locus tower** whose boundaries and laws are checked by the compiler:

```text
%DESIGN v1 (operational map)
  type                 ↔ Σ-proto (pure value record, no lifecycle/flow; ⊥ its decl)
  locus                ↔ Σ       (stateful node: params, birth/run/dissolve; ⊥ main)
  capacity / @form     ↔ K       (bounded arena & specialized collections; ⊥ the locus)
  params (child locus) ↔ ∥       (vertical-only ownership — never pass sibling handles!)
  topic / bus (<-)     ↔ Δ       (lateral pub/sub between siblings; ⊥ the seed)
  closure / on_failure ↔ ↑       (runtime invariants bubbling upward; orthogonal to fallible(E))
  api / http::Rest     ↔ Π       (typed external surface, codecs, roles, digests; ⊥ main)
  main locus           ↔ Σ.root  (closes the app graph ⊥: params, placement, bindings, claims)
  claims / constitution↔ Law     (compiler-proven architectural invariants, checked as errors)
  fleet locus          ↔ Multi-Σ (composes multiple main-locus binaries + cross-binary claims)
  dna / habitat        ↔ Org     (autonomous governed organism + local/remote infrastructure)
```

### Default Multi-Seed Architecture (`process × messaging` → `callstack` → `shared core`)
Never drop `main locus` or `claims` just to make unit tests work — **split testable domain seeds from thin `main locus` entrypoints**. For multi-binary repos, prefer a clean `apps/<bin>/` + `lib/<pkg>/` + shared `proto/`, `policy/`, and `fleet/` layout:

| Layer | Seed | What lives here | Verified by |
|---|---|---|---|
| **0. Values & Policy (`Σ-proto` + `Law`)** | `proto/` + `policy/` | `proto/`: pure `type`s, units (`ByteCount`, `Fee`), `distinct` IDs, `{ range: ... }`, `x?: T`, `@wire_case` enums, `topic`s (NO publishing loci!). `policy/law.hl`: shared `group`s & `constitution`s (`extends std::law::Standard`) | `hale check --units ./proto && hale doc --sigs ./proto` |
| **1. Domain (`Σ`)** | `lib/<pkg>/` or `core/` | `@sealed` `@form` loci, `closure` invariants, `api` surface, `tests/*_test.hl` | `hale check ./lib/<pkg> && hale test ./lib/<pkg>` |
| **2. Entrypoint (`main locus` `⊥`)** | `apps/<bin>/` or `app/` | `import "../../policy" as policy;`, local role groups (`may_be_empty` if omitted), `main locus App { claims { adopt ...; } params placement }`, whole-literal env injection in `fn main()` | `hale check --matrix . && hale verify ./apps/<bin> && hale build ./apps/<bin>` |
| **3. Multi-Binary (`fleet locus`)** | `fleet/` *(when >1 binary)* | `fleet locus` composing multiple entrypoints + cross-binary `bindings` & `claims` | `hale fleet check ./fleet` |

*(Only use a single seed with plain `fn main()` for tiny throwaway scripts or when a task spec explicitly requires a single directory.)*

---

## 2. Think in Hale First (Prioritized by Payoff — Don't Confuse Bug Prevention with Sugar)

### Tier A — High-ROI / Bug-Eliminating Idioms *(Adopt in greenfield AND prioritize when retrofitting existing code)*

| If you're about to write… | Reach for this in Hale instead | Read node |
|---|---|---|
| Bare `Int` for ms/ns/secs, bytes, money, priorities, counts, IDs *(biggest bug-prevention win!)* | **`quantity Int in B`**, **`Duration`/`Time`**, **`Int { range: 1..=10; }`**, **`distinct Int`/`U64`** + `hale check --units` | [topics/units-and-strong-types.md](topics/units-and-strong-types.md) |
| One monolithic `fn main()` or laws in `.md` prose | **`policy/law.hl` shared `constitution` + `hale.toml` `--matrix` + `@sealed` + `claims { adopt ...; }`** | [topics/architecture-and-laws.md](topics/architecture-and-laws.md) |
| `valid_priority(s)` / `column_from_str(s)` string ladders | **Auto-generated `E::parse(s)` / `E::name(v)` / `E::variants`** *(every payload-free enum has these; add `@wire_case(snake)` for wire casing & direct stringification)* | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| Secrets passed as plain `String` params or CLI flags | **`@sealed` + `std::secret::Signer`** (zero-reveal HMAC) or **`Credential`** (`reveal_text()` + `std::crypto` inline) | [topics/systems-and-secrets.md](topics/systems-and-secrets.md) |
| Sibling components calling each other directly | **`topic` + `bus { publish; subscribe; }`** (`Topic <- ev;`) | [topics/architecture-and-laws.md](topics/architecture-and-laws.md) |
| Linear `while` `find_index()` + `clone_cards()` + delete rebuild | **`@form(hashmap)`** (`capacity { pool entries of T indexed_by id; }`: `set`/`get`/`remove`) | [topics/collections-and-state.md](topics/collections-and-state.md) |
| Manual `is_route` + 405 + JSON error escaping | **`api` surface + `http::Rest`** (`at "PATCH /api/x/{id}"`, `status:`, `@not_found`, `fallback:`) | [topics/http-and-api.md](topics/http-and-api.md) |
| Custom WebSocket / SSE / MCP / Unix-RPC / DB repo glue | **`@repo(T)`**, mounted **`ws::Hub`**, **`std::http::SseWriter`**, **`mcp::Rpc`**, **`unix::Rpc`** | [topics/rpc-mcp-and-streaming.md](topics/rpc-mcp-and-streaming.md) |
| Hand-rolling NATS, Postgres, SQLite, migrations, TUI, or unit tables | Vendor **`hale-lang/pond`** (`[deps] pond = ...` + `hale fetch` + `vendor/pond/realtime/nats`, `pq`, `sqlite`, `units`, …) | [topics/pond-ecosystem.md](topics/pond-ecosystem.md) |
| Building a standalone or Habitat admin web UI from scratch | **Hale UI kit** (`@hale/tokens` + `@hale/components`, or zero-build `dna/face` CSS) served single-origin via `fallback:` + `[dna.ui.admin]` | [topics/web-ui-and-habitat-face.md](topics/web-ui-and-habitat-face.md) |
| Interfaces, `@ffi("c")`, `Drain<T>` batch rings, logging, CLI config, metrics, TLS | Structural **`interface`**, **`@ffi("c")`**, **`std::log`**, **`std::cli::Resolver`**, **`std::metrics`**, **`std::io::tls`** | [topics/language-and-ops-stdlib.md](topics/language-and-ops-stdlib.md) |
| Hand-maintained README config/API tables that drift | **Pure schema seed + `///` on `type`/`enum`/fields/`locus`/`api`** (`__` for internal helpers) → live **`hale doc`** / **`hale api export`** | [topics/testing-and-tools.md](topics/testing-and-tools.md) |
| Shell `for`-loops or grepping `proto/` / `vendor/pond/*` | **`hale doc --sigs <dir>`** (`0.47.0+`) & **`Toolchain::doc`** (`hale doc --sigs --stdlib std::<ns>`) | [topics/testing-and-tools.md](topics/testing-and-tools.md) |

### Tier B — Greenfield Ergonomics *(Great for new code; low ROI / optional churn on already-working code)*

| If you're writing new code and about to write… | Cleaner Hale form *(skip retrofitting stable schemas for this alone)* | Read node |
|---|---|---|
| Manual `has_title` + `title` PATCH fields | **`x?: T` optional fields** + **`Type::api_decode` / `Type::api_encode`** *(desugars to the same two fields; don't renumber stable protobufs just for sugar)* | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| `String` timestamps + `now_iso()` helpers | Native **`Time`** (`std::time::current()`, `std::time::iso8601(t)`; 27-char RFC 3339) | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| Manual UTF-8 byte loop or `/` scanner (`byte_at == 47`) | **`s.cp_count()`**, **`p.cut_last("/")`**, **`s.trim().lower()`**, **`s[lo..hi]`**, **`b'/'`** | [topics/strings-and-json.md](topics/strings-and-json.md) |
| `if s == "a" ... else if s == "b" ...` | **`match s { "a" \| "b" -> ..., _ -> ... }`** and **`.Variant`** shorthand | [topics/errors-and-control.md](topics/errors-and-control.md) |

---

## 3. Top 16 Instant-Fail Gotchas

1. **Field defaults BEFORE tags:** `max_bytes: ByteCount = 100MiB \`json:"max_bytes"\`;` — never tag before default. (`0B`/`0byte` lex cleanly since Hale `0.50.0`.)
2. **`bounded[T; N]` takes NO default** (starts empty) and uses **`xs.count()`** (NOT `len(xs)`), **`xs.at(i) or ...`**, **`xs.set(i, v) or ...`** (NOT `xs[i]`).
3. **Optional fields (`x?: T`) codec:** Use **`Type::api_decode` / `Type::api_encode`** (or `api` surfaces) so `has_x` flags are populated/omitted! Guard all-optional raw bodies with **`std::json::valid_object(req.body)`** before `api_decode`.
4. **`or` is mandatory on `fallible(E)` calls and forbidden on infallible calls:** NEVER bind a `() fallible(E)` call (`remove`, `write_file`, `rename`) with `let _ = ...;` — write it as a statement (`self.table.remove(id) or fail ...;`), and **always end `or { ... };` with a trailing semicolon**.
5. **Seed scope & test imports:** Every `.hl` directly inside one directory shares one scope — **NEVER** import sibling files. Tests in `seed/tests/*_test.hl` import their parent via `import ".." as core;` and a sibling seed via **`import "../../proto" as proto;`**.
6. **`api` `{param}` ⇄ request field law:** Every `{param}` in an `api` route MUST name a field on that RPC's request record; adapt the request record rather than breaking a locked route. Unannotated error variants map to **`422`** (use `@not_found`→404, `@conflict`→409).
7. **Bus, placement & multi-binary boot order:** In `params { }`, declare subscribers **before** publishers that fire at `birth`. In `placement { }`, on `0.54+` (`#2533`) `std::io::fs`, `std::io::file`, and DNS park cleanly on `where async_io` pools (treat file calls like `sleep` — **re-read locus fields afterward**); only `std::process` and stdin still require plain `cooperative(pool = work);`. Across binaries on `unix(...)`, **start subscribers first** (they create the socket!) after removing any stale `.sock`.
8. **`Credential.reveal_text()` taint law (`0.44.0`):** Must reach an outbound wire write (`headers`/`body`), whole-value comparison, or `@secret` param in the **same statement** (never `let`-bound/stored/returned). Pure `std::crypto` HMAC/SHA-2, `std::hex::encode`, and `std::text::base64` propagate safely inside that statement!
9. **`hale verify` advisories & zero silent `@unbounded` (DNA Standard):** Refactor loop/handler growth into per-iteration scratch helpers or prove bounds with `@bounded_by(name)` on HTTP handlers, **bus subscribers**, and `run()` loops — **never leave a silent bare `@unbounded`** (when `@unbounded` is genuinely needed, pair it with an explicit justification comment naming the external bound or tracking issue). Avoid `hot-path copy` on form cells and orphaned `///` comments.
10. **Tests (`*_test.hl`) must print NOTHING to `stdout` on pass** (`eprintln` is ok). `hale test` denies `std::process::run`, and `std::io::fs` has **no `rmdir`** (unlink payload files in `dissolve()`).
11. **`match` uses `->` (NOT `=>`).** No inline `fallible(A | B)` (name a union `type` first). No trailing commas on multi-line `fn` parameter lists. Negative `-1` works directly.
12. **Method chaining is for `std::str` & `std::bytes` ONLY** (`s.trim()`, `s.cp_count()`, `s.parse_int()`). `Time` uses `std::time::iso8601(t)` (27-char microsecond RFC 3339, NOT `t.iso8601()`!), and `len(s)` is a builtin (NOT `s.len()`).
13. **Strings & escapes:** One-line raw JSON is **`r#"{"ok":true}"#`**; `"""` MUST end its opening line. `\u{...}`/`\xNN` are lex errors; `String` is NUL-terminated (use `Bytes`/`req.body_bytes` for binary data).
14. **Raw `std::http::is_route` short-circuit:** A missed `is_route` clears `ctx.params`! Read `path_param(ctx.params, "id")` **after** `is_route` matches, and combine `PATCH || PUT` with `||`.
15. **Shell & workflow hygiene:** Never dump temp files to dotfiles; never send heredocs (`<<'EOF'`) or multi-line scripts to `Ops::exec` (write a `.sh` file or use one line).
16. **Fast discovery & compiler oracle (~150ms):** On `hale 0.53.0+`, **`hale doc`** covers built-in surfaces (`ws::Hub`, `mcp::Rpc`, `@repo`, `api::serve`), `@form(ring_buffer)`, `takeover_raw`, and every `std::*` symbol (`hale doc --sigs <dir>` for `proto/` or `vendor/pond/*`). Put `.hl` on disk early instead of burning rounds guessing!

---

## 4. Knowledge Graph Index (Read On Demand · Machine Manifest: [index.json](index.json))

- **[topics/architecture-and-laws.md](topics/architecture-and-laws.md)** `[%DESIGN v1, main locus, configured main, policy/law.hl, constitution, extends std::law::Standard, may_be_empty, program, hale.toml --matrix, @sealed, bus, topic, placement, fleet locus, unix boot order]`
- **[topics/units-and-strong-types.md](topics/units-and-strong-types.md)** `[unit, quantity, ByteCount, 0B, distinct Int/U64, { range: low..=high }, or clamp/wrap, boundary { round: }, point, Duration, hale check --units]`
- **[topics/systems-and-secrets.md](topics/systems-and-secrets.md)** `[std::secret::Credential/Signer, reveal_text taint, SigV4, std::crypto, std::hex, base64, std::http::request, ClientRequest, Bytes, BytesBuilder, std::io::fs, mount sentinel]`
- **[topics/data-and-codecs.md](topics/data-and-codecs.md)** `[type, x?: T, has_x, clearable, api_decode/api_encode, valid_object, JsonError, @wire_case, E::parse/name, Time microsecond RFC3339, distinct, @display]`
- **[topics/collections-and-state.md](topics/collections-and-state.md)** `[@form(hashmap|vec|set|lru_cache|heap|ring_buffer), indexed_by, wrapper records, lru no-iteration, hot-path copy, bounded[T; N], [T; N]]`
- **[topics/http-and-api.md](topics/http-and-api.md)** `[api surface, http::Rest, role admin, requires: [admin], RoleSource, [environments.<env>.roles], route param law, 404/409/422 status table, fallback:, NoBearer, std::http::Server, body_bytes, takeover_raw binary download, bus+Server co-hosting, is_route, path_param]`
- **[topics/pond-ecosystem.md](topics/pond-ecosystem.md)** `[hale-lang/pond, [deps], hale fetch, vendor/pond, realtime/nats, NatsConn, NatsAdapter, NatsClient, NatsFake, pq, sqlite, db, migrations, jobs, units, websocket, tui, superseded std::]`
- **[topics/rpc-mcp-and-streaming.md](topics/rpc-mcp-and-streaming.md)** `[@repo(T), db:"id,key", @effects(is:), @idempotent, mounted ws::Hub, hubs: pairs, SseWriter, BodyWriter, mcp::Rpc, BearerSource, unix::Rpc, params order, receivers nominal typing, hale check --api]`
- **[topics/strings-and-json.md](topics/strings-and-json.md)** `[s.trim/lower/cp_count/cut/cut_last/parse_int, s[lo..hi], b'/', r#"..."#, escapes, ByteView, std::regex warning, std::json::*]`
- **[topics/errors-and-control.md](topics/errors-and-control.md)** `[fallible(E), fail, or { }; semicolon, testing errors, () fallible, named union errors, @raise, match ->, .Variant, if let, no trailing fn comma]`
- **[topics/loci-and-packages.md](topics/loci-and-packages.md)** `[locus lifecycle, birth/run/dissolve, seeds, sibling test import ../../proto, atomic save, @bounded_by on bus/run, /// below attributes, small-context factoring without locus churn, hale verify]`
- **[topics/testing-and-tools.md](topics/testing-and-tools.md)** `[*_test.hl, std::test::*, test sandbox limits, no rmdir, dissolve() cleanup, Ops::exec shell hygiene, Toolchain::*, hale doc, /// doc comments, __ internal prefix, self-documenting schemas, hale api export/describe/call/watch/admin/iris/replay/bench]`
- **[topics/language-and-ops-stdlib.md](topics/language-and-ops-stdlib.md)** `[interface, U8..U64, std::math, std::decimal, Drain<T> batch shm_ring, @ffi("c"), hale.toml [ffi], std::log, std::cli::Resolver, std::metrics, std::io::tls]`
- **[topics/dna-and-habitat.md](topics/dna-and-habitat.md)** `[DNA Architectural Engineering Standard, no silent @unbounded, spec/ contracts, api::client, std::api::test::Rpc, @no_syscall/@deterministic/@runs_under, std::observe::Probes, heart app.<app>.<event>, dna::Dna, thoughts layer, hale dna key, hale habitat]`
- **[topics/web-ui-and-habitat-face.md](topics/web-ui-and-habitat-face.md)** `[[dna.ui.admin], operator-token, single-origin SPA fallback, binary font takeover_raw, SSE via fetch, @hale/tokens, @hale/components, dna/face zero-build CSS]`
- **[README.md](README.md)** `[fold-in guide for hale/wand, 3-tier token budgets, primer.sh 1-to-1 mapping, verify_handbook.sh CI gate]`
- **Compiler-Verified Recipes (checked, tested, formatted & verified with 0 findings via [verify_handbook.sh](verify_handbook.sh)):**
  - **[recipes/tower/](recipes/tower/app/main.hl)** *(Recommended default for a service!)* — Multi-seed layered tower (`core/` + `app/` `main locus`, `http::Rest` + `fallback:`, 5 `claims`, `hale verify` 0 findings).
  - **[recipes/systems/](recipes/systems/app/main.hl)** *(Secrets, crypto, outbound HTTP & atomic fs!)* — `@sealed` `Credential.reveal_text()` + `hmac_sha256` + `std::hex::encode` + `std::http::request`, atomic `std::io::fs` + mount sentinel, configured `main locus` env injection, `hale verify` 0 findings!
  - **[recipes/fleet/](recipes/fleet/policy/law.hl)** *(Multi-binary platform, shared constitution & strong units!)* — Pure `proto/` (`Fee`, `JobId`, `PriorityLevel`, `JobCount`, `Duration`), shared `policy/law.hl` (`PlatformBase extends std::law::Standard` → `GatewayLaw`/`WorkerLaw`), `hale.toml` + `hale check --matrix`, `closure`/`on_failure`, `@form(heap)`/`@form(lru_cache)`, `hale fleet check`.
  - **[recipes/frontier/](recipes/frontier/app/main.hl)** *(Frontier surfaces — `@repo`, `ws::Hub`, `SseWriter`, `mcp::Rpc`, `unix::Rpc` & open enum!)* — `@repo(Job)` behind `@sealed` service, mounted `ws::Hub` + `SseWriter`, `mcp::Rpc` + `BearerSource`, `unix::Rpc`, open ``Other(String) `json:",other"` `` enum, `hale verify` `0 findings`.
  - **[recipes/crud/main.hl](recipes/crud/main.hl)** + **[recipes/crud/tests/crud_test.hl](recipes/crud/tests/crud_test.hl)** — Single-seed `std::http::Server` fallback for exact custom error JSON/status codes.
- **Role Hats for Agent Harnesses (`wand` / MCP):**
  - **[HAT.md](HAT.md)** — Tier-0 always-on `hale` builder hat (`main`, `<= 1.5K` tokens).
  - **[hats/hale-planner.md](hats/hale-planner.md)** — Architecture-aware Hale `planner` hat (Layer 0→1→2→3 staging, seam locking, parallel fan-out).
  - **[hats/hale-reviewer.md](hats/hale-reviewer.md)** — Read-only Hale `reviewer` / `meta` hat (`%DESIGN v1`, `hale verify`, anti-C-in-Hale audit).
  - **[hats/hale-ops.md](hats/hale-ops.md)** — Shell-ruling guidance for `ops` on Hale repos.
