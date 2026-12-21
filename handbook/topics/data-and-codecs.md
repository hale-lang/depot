# Data, Enums, Optional Fields & JSON Codecs

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [units-and-strong-types.md](units-and-strong-types.md) · [collections-and-state.md](collections-and-state.md) · [strings-and-json.md](strings-and-json.md) · [http-and-api.md](http-and-api.md)

## 1. Records (`type`)

Records are pure, value-copied data declared at top level (never inside a `locus`; cannot hold a `locus` field).

```hale
type CardId = distinct Int;

type Card {
    id: CardId `json:"id"`;
    title: String `json:"title"`;
    priority: Priority = Priority::Medium `json:"priority"`;  // default BEFORE tag!
    tags: bounded[String; 8] `json:"tags"`;                   // bounded takes NO default
    created_at: Time `json:"created_at"`;
}
```

- **Default syntax:** always `field: T = default \`json:"name"\`;`. Nested defaults name their type (`meta: Meta = Meta { };`, never `= { };`).
- **Mutation:** `let` is immutable (including fields/elements); write `let mut c = ...;` to mutate fields. Passing a record to a function `fn bump(r: Card)` lets `bump` mutate caller fields directly.

## 2. Optional Fields (`x?: T`) — Use This for PATCH / Partial Updates!

Never hand-write `has_title: Bool` + `find_string_field` loops. Declare `x?: T` on a record:

```hale
type PatchCard {
    title?: String;
    priority?: Priority;
    column?: Column;
    tags?: bounded[String; 8];
    due_at?: Time clearable;    // also adds `clear_due_at: Bool` for explicit JSON `null`
}
```

- **`x?: T`** automatically adds `has_x: Bool` (and `x?: T clearable` adds `clear_x: Bool`).
- Writing `p.title = "new"` or spelling `PatchCard { title: "new" }` automatically sets `p.has_title = true`.
- **CRITICAL (`hale 0.44`):** Decode/encode records with `x?: T` using **`PatchCard::api_decode(json_str)`** and **`PatchCard::api_encode(val)`** (or via an `api` surface / `http::Rest`)!
  - `api_decode` sets `has_x = true` **only** for keys actually present in the JSON object, rejects wrong types / invalid enum strings, and works **even without `` `json:"..."` `` tags** (uses field names or `json:` tags if present).
  - **All-optional guard:** When *every* field on a record is `x?: T`, validate with `if !std::json::valid_object(req.body) { ... }` **before** `api_decode(req.body)` so non-JSON / non-object bodies are rejected with 400!
  - `api_encode` omits absent optional fields cleanly (`{"id":1,"status":"doing"}`).
  - *Gotcha:* `Type::from_json` / `Type::to_json` treats `has_x` as a literal JSON key — prefer `api_decode` / `api_encode` uniformly!
  - **`JsonError` fields:** `err.kind` (`"missing_field"`, `"wrong_type"`, `"invalid"`, …) and `err.field` (field name).
- `?` is valid **only** on record fields (never on params, locals, or return types — use `fallible(E)` for computations that can fail).
- **Retrofit note:** `x?: T` desugars to the exact `(x: T, has_x: Bool)` pair you would write by hand. Prefer it in greenfield structs; on an existing stable codebase (especially one with committed protobuf/wire layouts), converting working manual `has_*` fields is cosmetic and rarely worth schema churn on its own.

## 3. Enums (Auto `parse`/`name`/`variants` & `@wire_case`)

Never hand-write `valid_priority(s)` or `column_from_str(s)`! The compiler generates 4 operations automatically for **every** payload-free enum `E` — **even without `@wire_case`** (a plain enum uses its declared variant names such as `"Todo"` / `"FastPath"`):

```hale
type Mode = enum { FastPath, SlowPath };
// Already generated without @wire_case:
//   Mode::parse("FastPath") -> Mode fallible(ParseError)
//   Mode::name(Mode::FastPath) -> "FastPath"
//   Mode::variants -> [Mode; 2],  Mode::index(v) -> Int

// Add @wire_case(...) when you want transformed wire casing AND direct stringification:
@wire_case(snake)
type Column = enum { Todo, Doing, Done };
//   Column::parse("doing") -> Column fallible(ParseError)
//   Column::name(Column::Doing) -> "doing"
```

- `@wire_case` supports `snake`, `screaming_snake`, `kebab`, `lower`.
- **Direct stringification (`0.45+`) & display lint (`0.52+`, `#2509`):** Payload-free `@wire_case` enum variants stringify directly to their wire name in `to_string(v)`, `f"{v}"`, and `+` (add `@display(...)` to override). Since `0.52.0` (`#2509`), rendering a plain enum variant with no `@wire_case` or `@display` text warns in `hale check` and fails `hale verify` — migrate with `@wire_case`, `E::name(x)`, `@display(...)`, or `{x:?}` for debug output.
- **Strict compile checks (`0.45+`):** Unreachable/dead `match` arms and duplicate method names on a locus are compile errors in `hale check`.
- **Open / extensible wire enums (`Other(String) \`json:",other"\``):**
  ```hale
  @wire_case(snake)
  type BackendKind = enum { Local, Mount, Object, Other(String) `json:",other"`, };
  ```
  - Unknown wire strings decode into `BackendKind::Other("ceph")` and round-trip back out via `BackendKind::name(...)` instead of failing decode.
  - **CRITICAL (`parse` becomes infallible!):** On an enum with ``Other(String) `json:",other"` ``, `BackendKind::parse(s)` returns `BackendKind` directly (NOT `fallible(ParseError)` — do NOT attach `or ...`!).
  - **CRITICAL (use `api_encode` / `api_decode`):** Records containing a payload enum variant (including ``Other(String) `json:",other"` ``) encode/decode via **`T::api_encode` / `T::api_decode`** (not `to_json`/`from_json`).
  - Match every variant exhaustively (`match kind { .Local -> ..., .Mount -> ..., .Object -> ..., .Other(name) -> ... }`) with no swallowing `_` wildcard!
- Tagged payload enums (great for errors):
  ```hale
  type ApiError = enum {
      @not_found NotFound(String),
      @conflict Conflict(String),
      Invalid(String),
  };
  ```
- Set unions (`A | B`): `type Inbound = Book | Trade;` matched as `Book(b) -> ..., Trade(t) -> ...`.

## 4. Built-in Domain Types

- **`Time`:** native UTC nanosecond instant (`std::time::current()`). Serializes/parses automatically as RFC 3339 **with microsecond precision** (e.g. `"2026-12-13T22:58:16.747946Z"` — **27 chars**, NOT whole-second 20 chars!) in `to_json`/`from_json`, `api_encode`/`api_decode`, and `std::time::iso8601(t)`. Format to String with **`std::time::iso8601(t)`** or `to_string(t)` (NOT `t.iso8601()` — `Time` has no method-chaining!). If a wire protocol (like AWS SigV4) needs whole seconds, slice `iso[0..19] + "Z"` or build from `std::time::unix(t)`. Arithmetic: `Time ± Duration -> Time`, `Time - Time -> Duration` (e.g., `50ms`, `2s`, `1min`).
- **`Decimal<S>`:** exact fixed-scale decimal (`42.50d`), serializes without float drift.
- **`distinct` IDs, units & bounded ranges:** Prefer `type CardId = distinct Int;`, `type ByteCount = quantity Int in B;`, and `type PriorityLevel = Int { range: 1..=10; }` over raw `Int` (wire-validated automatically on `api_decode`/`from_json` and audited by `hale check --units`). See [units-and-strong-types.md](units-and-strong-types.md).
- **`@display(...)`:** declare display templates on records or enum variants (`@display("${dollars}.{cents:0>2}")`) used automatically by `println`, `to_string`, `+`, and f-strings.

## 5. Codec Quick Comparison

| Need | Call | Notes |
|---|---|---|
| Record with `x?: T` optional fields (PATCH, sparse wire records) | `T::api_decode(s) or ...` / `T::api_encode(v)` | Sets `has_x`, omits absent fields, validates enums/types, no `json:` tag required |
| Fixed non-optional record with `` `json:"..."` `` tags | `T::from_json(s) or ...` / `T::to_json(v)` | Missing required fields (no default) fail with `JsonError { kind: "missing_field", field }` |
| Base16 / Base64 binary codecs | `std::hex::encode(b)` / `std::hex::decode(s) or ...` · `std::text::base64::encode(b)` / `decode(s)` | `hex::decode` returns `Bytes fallible(ParseError)` directly (NOT an enum!) |
| Ad-hoc / untrusted / dynamic JSON inspection | `std::json::*` | See [strings-and-json.md](strings-and-json.md) |
