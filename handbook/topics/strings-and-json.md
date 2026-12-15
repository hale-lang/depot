# Strings, Bytes & Dynamic JSON

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [data-and-codecs.md](data-and-codecs.md) · [systems-and-secrets.md](systems-and-secrets.md) · [testing-and-tools.md](testing-and-tools.md)

## 1. String Method Chaining & Builtins

Any `std::str::fn(s, ...)` whose first argument is `String` (or `ByteView`) can be called directly as a chained method on the value:

```hale
let clean = raw.trim().lower();
let port = " 8080 ".trim().parse_int() or 8080;
let (dir, file) = path.cut_last("/") or (".", path);   // no manual `/` scanning!
let chars = title.cp_count();                           // UTF-8 codepoint count (no manual byte loop!)
let prefix_ok = s.starts_with("/api/");
```

- **Builtins (NOT methods):** `len(s)` (byte length — NEVER `s.len()` or `std::str::length`), `to_string(x)`, `println(...)`, `eprintln(...)`.
- **Slicing:** `s[lo..hi]`, `s[lo..]`, `s[..hi]` (byte offsets, clamped). There is no `s[i]` or `for c in s`.
- **Byte literals:** compare bytes with `b'/'`, `b'a'`, never bare ASCII numbers like `47`.
- **String building in a loop:** `let mut out = ""; out += chunk;` is O(n) amortized as long as `out` is not passed to user fns inside the loop.

## 2. Literals: F-Strings, Raw Strings, Block Strings

- **F-strings:** `f"card #{id}: {title}"` (escape literal braces as `{{` / `}}`: `f"{{\"ok\":true}}"`).
- **One-line raw strings** (no backslash escaping needed — great for JSON literals & regexes!):
  - `r"\d+"` or with embedded quotes: **`r#"{"title":"hi","tags":["a","b"]}"#`**!
- **Multi-line block strings:** opening `"""` MUST end its line; closing `"""` on its own line strips common indent:
  ```hale
  let doc = """
      {"title": "hello"}
      """;
  ```
- **String escapes & NUL semantics:** Standard escapes `\\`, `\"`, `\n`, `\r`, `\t` work; **`\u{...}` and `\xNN` are lex errors** (build raw bytes with `std::bytes::BytesBuilder` / `std::hex::decode` instead). `String` is NUL-terminated internally — a NUL byte truncates a `String` view (use `Bytes` / `req.body_bytes` for arbitrary binary payloads).

## 3. Single-Pass Text Iteration (Never `while` + Re-Slice!)

```hale
for part in s.split(",") { ... }                         // empty parts kept
for line in text.lines() { ... }                         // strips \r\n and \n
for word in text.words() { ... }                         // splits ASCII whitespace, no empties
let n = text.words().filter(len(it) > 2).count();        // one-pass element chain
```

- `std::str::split_into(s, sep, vec_locus)` requires a **`@form(vec)`** locus (NOT `bounded[String; N]`) and returns `()` (not fallible — no `or`!). To fill a `bounded[String; N]`, loop `for part in s.split(sep) { out.push(part) or discard; }`.

## 4. Zero-Rescan Scanning (`ByteView`) & Validation Gotchas

When you genuinely need byte-level scanning:

```hale
let bv = std::str::bytes_view(s);           // construct ByteView ONCE (bv.n = byte len)
let b  = bv.byte_at(i);                     // 0..255, or -1 if out of bounds
let sub = bv.slice(lo, hi);                 // String slice from ByteView
let pos = bv.find(":", start);              // -1 if not found
```

- **ByteView vs String (`0.44.0`):** Functions expecting `std::str::ByteView` do not implicitly convert `String` — pass `std::str::bytes_view(s)`.
- **Do NOT use `std::regex` for input validation:** `std::regex::matches` is exact-string-only and `find` has quirks — validate slugs, bucket names, and keys with clean `bytes_view(s)` / `byte_at(i)` or `split(...)` loops.
- **`std::bytes::from_int(n)` yields ONE byte (low 8 bits)** — not a decimal string (`to_string(n)`) and not a multi-byte UTF-8 sequence. See [systems-and-secrets.md](systems-and-secrets.md) for `BytesBuilder` and binary codecs.

## 5. Essential `std::str` Quick Table

| Function | Signature | Notes |
|---|---|---|
| `trim` / `trim_start` / `trim_end` | `(String) -> String` | Strips ASCII whitespace |
| `trim_prefix` / `trim_suffix` | `(String, String) -> String` | Strips one affix if present |
| `cut` / `cut_last` | `(String, String) -> (String, String) fallible(ParseError)` | Split once on first/last `sep` |
| `lower` / `upper` / `eq_ignore_case` | `(String, ...) -> String \| Bool` | ASCII case helpers |
| `contains` / `starts_with` / `ends_with` | `(String, String) -> Bool` | Substring checks |
| `replace` | `(String, String, String) -> String` | Replaces all occurrences |
| `index_of` / `last_index_of` | `(String, String) -> Int` | Byte offset or `-1` |
| `cp_count` | `(String) -> Int` | UTF-8 codepoints (`-1` on invalid UTF-8) |
| `parse_int` / `parse_float` / `parse_bool` | `(String) -> T fallible(ParseError)` | Strict parsing (`can_parse_int` for Bool) |

## 6. Dynamic JSON (`std::json`) — Only When Typed Codecs Don't Fit

Prefer `Type::api_decode` / `Type::api_encode` ([data-and-codecs.md](data-and-codecs.md)) for known schemas. For dynamic or untyped JSON:

- `std::json::valid(s) -> Bool` / `std::json::valid_object(s) -> Bool`
- `std::json::string_field(doc, key) -> JsonString` (`.kind`: `"string"|"null"|"missing"|"number"|"bool"|"array"|"object"|"invalid"`, `.text`: decoded string)
- `std::json::find_string_field(doc, key)`, `find_int_field`, `find_bool_field`, `find_field_raw` (raw JSON substring for nested objects/arrays)
- Array cursor: `let mut it = std::json::array_first(arr); while !it.done { ... it = std::json::array_next(it); }`
- Streaming writer: `let b = std::json::Builder { }; b.begin_object(); b.string_field("k", "v"); b.end_object(); let s = b.result();`
- `std::json::escape_string(s)` / `unescape_string(s)`
