# Hale Agent Handbook (v2.2 · Hale 0.41)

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
```

### Default Multi-Seed Architecture (Use This for Every Real Service!)
Never drop `main locus` or `claims` just to make unit tests work — **split the testable domain seed from the thin entrypoint seed** (the exact pattern used by `wand` itself):

| Layer | Seed | What lives here | Verified by |
|---|---|---|---|
| **0–1. Domain (`Σ-proto` + `Σ`)** | `core/` (or `store/`) | `type` records, `x?: T`, `@wire_case` enums, `topic`s, `@sealed` `@form` loci, `api` surface, `tests/*_test.hl` | `hale check ./core && hale test ./core` |
| **2. Entrypoint (`main locus` `⊥`)** | `app/` (or `server/`) | `import "../core" as core;`, `main locus App { claims { ... } params { ... } placement { ... } }` | `hale check ./app && hale verify ./app && hale build ./app` |
| **3. Multi-Binary (`fleet locus`)** | `fleet/` *(when >1 binary)* | `fleet locus` composing multiple entrypoints + cross-binary `claims` | `hale fleet check ./fleet` |

*(Only use a single seed with plain `fn main()` for tiny throwaway scripts or when a task spec explicitly requires a single directory.)*

---

## 2. Think in Hale First (Architecture & Idioms — Never Write "C-in-Hale")

| If you're about to write… | Reach for this in Hale instead | Read node |
|---|---|---|
| One monolithic `fn main()` with comments about boundaries | **`core/` + `app/` `main locus` + `@sealed` + `claims { ... }`** (compiler-proven laws!) | [topics/architecture-and-laws.md](topics/architecture-and-laws.md) |
| Manual `is_route` + 405 + JSON error escaping | **`api` surface + `http::Rest`** (`at "PATCH /api/x/{id}"`, `status:`, `@not_found`, `fallback:`) | [topics/http-and-api.md](topics/http-and-api.md) |
| Sibling components calling each other directly | **`topic` + `bus { publish; subscribe; }`** (`Topic <- ev;`) | [topics/architecture-and-laws.md](topics/architecture-and-laws.md) |
| Manual `has_title`/`has_tags` PATCH struct + `find_string_field` | **`x?: T` optional fields** + **`Type::api_decode` / `Type::api_encode`** (auto `has_x`!) | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| `valid_priority(s)` / `column_from_str(s)` ladders | **`@wire_case(snake) type E = enum { ... };`** + auto **`E::parse(s)`** & **`E::name(v)`** | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| `String` timestamps + `now_iso()` helpers | Native **`Time`** (`std::time::current()`, `std::time::iso8601(t)`; RFC 3339 in JSON!) | [topics/data-and-codecs.md](topics/data-and-codecs.md) |
| Linear `while` `find_index()` + `clone_cards()` + delete rebuild | **`@form(hashmap)`** (`capacity { pool entries of T indexed_by id; }`: `set`/`get`/`remove`) | [topics/collections-and-state.md](topics/collections-and-state.md) |
| Manual UTF-8 byte loop or `/` scanner (`byte_at == 47`) | **`s.cp_count()`**, **`p.cut_last("/")`**, **`s.trim().lower()`**, **`s[lo..hi]`**, **`b'/'`** | [topics/strings-and-json.md](topics/strings-and-json.md) |
| `if s == "a" ... else if s == "b" ...` | **`match s { "a" \| "b" -> ..., _ -> ... }`** and **`.Variant`** shorthand | [topics/errors-and-control.md](topics/errors-and-control.md) |
| Shell `for`-loops probing stdlib names or `ls ~/.local` | **`Toolchain::doc`** (or `hale doc --stdlib` — live compiler-generated stdlib docs!) | [topics/testing-and-tools.md](topics/testing-and-tools.md) |

---

## 3. Top 14 Instant-Fail Gotchas

1. **Field defaults BEFORE tags:** `next_id: Int = 1 \`json:"next_id"\`;` — never tag before default.
2. **`bounded[T; N]` takes NO default** (starts empty) and uses **`xs.count()`** (NOT `len(xs)`), **`xs.at(i) or ...`**, **`xs.set(i, v) or ...`** (NOT `xs[i]`).
3. **Optional fields (`x?: T`) codec:** Use **`Type::api_decode` / `Type::api_encode`** (or `api` surfaces) so `has_x` flags are populated/omitted! (`Type::from_json` treats `has_x` as a literal JSON key in 0.41.) When **all** fields on a record are `x?: T`, guard raw request bodies with **`std::json::valid_object(req.body)`** before `api_decode` so malformed non-JSON is rejected cleanly.
4. **`or` is mandatory on `fallible(E)` calls and forbidden on infallible calls:** NEVER bind a `() fallible(E)` call (`remove`, `write_file`, `rename`) with `let _ = ...;` — write it as a statement (`self.table.remove(id) or fail ...;`).
5. **Seed scope:** Every `.hl` directly inside one directory shares one scope — **NEVER** import sibling files. Tests in `tests/*_test.hl` import the parent via `import ".." as core;`.
6. **Bus & placement rules:** In `main locus` `params { }`, declare bus subscribers **before** publishers that fire at `birth`. In `placement { }`, omit `where async_io` on pools holding blocking `std::io::fs` / `std::process` loci (`cooperative(pool = work);`) — every entry on a pool must agree on `where async_io` or omit it (there is NO `where blocking_io` or `blocking(...)`).
7. **`hale verify` advisories:** Intentional domain-capped hashmap inserts or raw HTTP handlers under `hale verify` take `@bounded_by(name)` (preferred) or `@unbounded`.
8. **Tests (`*_test.hl`) must write NOTHING to `stdout` on pass** (`eprintln` is ok).
9. **`match` uses `->` (NOT `=>`).** Loops are `while`, `for x in xs`, or `for i in 0..n`. Negative `-1` works directly (never `0 - 1`).
10. **Method chaining is for `std::str` & `std::bytes` ONLY** (`s.trim()`, `s.cp_count()`, `s.parse_int()`) — `Time` uses `std::time::iso8601(t)` or `to_string(t)` (NOT `t.iso8601()`!), and `len(s)` is a builtin (NOT `s.len()`).
11. **Raw & block strings:** One-line raw JSON with quotes is **`r#"{"ok":true}"#`**; multi-line `"""` MUST end its opening line.
12. **Raw `std::http::is_route` short-circuit:** A missed `is_route(ctx, ...)` clears `ctx.params` captures! Always read `path_param(ctx.params, "id")` **after** `is_route` matches, and short-circuit `PATCH || PUT` with `||`. Inspect `req.method`/`req.path`/`req.body` (not `ctx.method`).
13. **Never dump temp files to dotfiles** (e.g. `.hale-doc.txt` triggers `guard` dotfile checks) — query **`Toolchain::doc`** directly (or `hale doc --stdlib | awk ...` outside `wand`).
14. **Compiler is your fast oracle (~150ms):** prefer **`Toolchain::check`**, **`Toolchain::verify`**, **`Toolchain::test`**, **`Toolchain::build`**, **`Toolchain::fmt`**, and **`Toolchain::doc`** over shell `hale ...` commands.

---

## 4. Knowledge Graph Index (Read On Demand)

- **[topics/architecture-and-laws.md](topics/architecture-and-laws.md)** `[%DESIGN v1, main locus, claims, group, constitution, @sealed, bus, topic, placement, fleet locus]`
- **[topics/data-and-codecs.md](topics/data-and-codecs.md)** `[type, x?: T, has_x, clearable, api_decode/api_encode, valid_object, JsonError, @wire_case, E::parse/name, Time, std::time::iso8601, distinct, @display]`
- **[topics/collections-and-state.md](topics/collections-and-state.md)** `[@form(hashmap|vec|set|lru_cache|heap|ring_buffer), indexed_by, .entries, .items, bounded[T; N], [T; N]]`
- **[topics/http-and-api.md](topics/http-and-api.md)** `[api surface, http::Rest, at "METHOD /path", status:, @not_found/@conflict, fallback:, NoBearer, std::http::Server, Handler, Request, Response, is_route, path_param]`
- **[topics/strings-and-json.md](topics/strings-and-json.md)** `[s.trim/lower/cp_count/cut/cut_last/parse_int, s[lo..hi], b'/', r#"..."#, ByteView, std::json::valid_object/string_field/Builder/array_first]`
- **[topics/errors-and-control.md](topics/errors-and-control.md)** `[fallible(E), fail, or fallback/raise/fail/discard, IoError, ParseError, @raise, union errors, match ->, .Variant, if let, let ... else]`
- **[topics/loci-and-packages.md](topics/loci-and-packages.md)** `[locus lifecycle, birth/run/dissolve, seeds, import, std::io::fs atomic save, @bounded_by/@unbounded, hale verify]`
- **[topics/testing-and-tools.md](topics/testing-and-tools.md)** `[*_test.hl, std::test::*, std::env::var, std::process::pid, dissolve() cleanup, Toolchain::*, hale doc --stdlib]`
- **Compiler-Verified Recipes (checked, tested & verified with 0 findings):**
  - **[recipes/tower/](recipes/tower/app/main.hl)** *(Recommended default for a single service!)* — Multi-seed layered tower: [core/store.hl](recipes/tower/core/store.hl) (`@sealed`, `@form(hashmap)`, `x?: T`, `api BoardApi`, `bus`), [core/tests/store_test.hl](recipes/tower/core/tests/store_test.hl) (`hale test` green), + [app/main.hl](recipes/tower/app/main.hl) (`main locus App`, `http::Rest` + `fallback:`, `placement`, 5 compiler-proven `claims`, `hale verify` 0 findings!).
  - **[recipes/fleet/](recipes/fleet/fleet/main.hl)** *(Multi-binary platform & constitutions!)* — Verified `constitution`/`adopt`, `forbid reaches ... avoiding ...`, `closure`/`on_failure`, `@form(heap)`/`@form(lru_cache)`, + `fleet locus` checked with `hale fleet check`!
  - **[recipes/crud/main.hl](recipes/crud/main.hl)** + **[recipes/crud/tests/crud_test.hl](recipes/crud/tests/crud_test.hl)** — Single-seed `std::http::Server` fallback when a spec demands custom `{"error":"..."}` JSON bodies and exact HTTP status codes.
