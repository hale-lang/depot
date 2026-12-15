# Errors (`fallible`) & Control Flow

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [data-and-codecs.md](data-and-codecs.md) · [loci-and-packages.md](loci-and-packages.md)

## 1. `fallible(E)` & Mandatory `or` Dispositions

Hale has no `Result<T, E>`, `Option<T>`, or exceptions. Every `fallible(E)` call MUST be addressed immediately at the call site with `or` (and an infallible call MUST NOT have `or`):

```hale
fn load_port(raw: String) -> Int fallible(AppError) {
    return raw.trim().parse_int() or fail AppError::BadPort(err.input);
}
```

| `or` Form | Example | Rules |
|---|---|---|
| Fallback value | `s.parse_int() or -1` | Same type as success (`T`); `err: E` is in scope |
| Fallback block | `parse(s) or { return error_resp(400, err.kind); };` | In value position, must return `T` or diverge (`return`, `fail`, `break`, `continue`, `violate`). **Always terminate `or { ... };` with `;`!** |
| Propagate | `self.save() or raise;` | Requires enclosing fn to be `fallible(E)` (or a named union `type` / `@raise` conversion) |
| Translate | `table.get(id) or fail ApiError::NotFound("missing")` | Fails enclosing `fallible(ApiError)` fn |
| Handler fn | `std::io::fs::read_file(p) or handle_io(err)` | Helper `fn(E) -> T` |
| Discard | `std::io::fs::mkdir(dir) or discard;` | Statement position ONLY (never `let x = ... or discard;`) |

- **CRITICAL — `or { ... };` trailing semicolon:** Always write `;` after `or { ... }` when used as a statement or `let` initializer (`let v = f() or { fail E::Bad; };`). Omitting `;` after a `fail` block causes cascading `expected top-level declaration, got RBrace` errors ~30–50 lines below!
- **CRITICAL — `() fallible(E)` calls can NEVER be bound:** Never write `let _ = fn_returning_unit() or ...;`! A `() fallible(E)` call (`table.remove(id)`, `fs::write_file(...)`, `fs::rename(...)`) produces no value — call it as a statement directly, including when capturing errors in tests:
  ```hale
  self.table.remove(id) or fail ApiError::NotFound("not found");

  // Testing a value-returning or ()-returning fallible call's error variant:
  let mut tag = "ok";
  let _v = store.get(id) or { return error_tag(err); };      // value-position capture (diverges)
  store.delete(id) or { tag = error_tag(err); };             // ()-returning statement capture
  ```
- **No `fallible(E)` on lifecycle hooks (`birth`/`run`/`dissolve`) or bus handlers** — address fallible calls inside them with `or` or call a helper `fn`.
- **Error union sets & `@raise`:** Union errors must be a **named `type`**, NEVER inline `fallible(IoError | ParseError)` in a `fn` signature (which parse-fails on `|`):
  ```hale
  type LoadErr = IoError | ParseError;       // named union type; `or raise` auto-wraps into it
  fn load() -> String fallible(LoadErr) { ... }
  @raise fn to_app(e: IoError) -> AppErr { return AppErr { msg: e.detail }; }
  ```

## 2. `match`, String Patterns, `.Variant`, `if let`, `let ... else`

`match` is an expression (produces a value directly) and uses **`->`** (NEVER `=>`):

```hale
let (status, msg) = match err {
    .NotFound(m) -> (404, m),              // leading-dot shorthand when subject is an enum!
    .Conflict(m) -> (409, m),
    .Invalid(m)  -> (400, m),
    .Internal(m) -> (500, m),
};

// Prefer `match` with `|` over `if s == "a" || s == "b"` ladders:
let mime = match ext {
    "html" | "htm" -> "text/html; charset=utf-8",
    "js"           -> "application/javascript; charset=utf-8",
    "css"          -> "text/css; charset=utf-8",
    _              -> "application/octet-stream",
};
```

- **`match` arm syntax gotchas:**
  - Always separate arms with **commas `,`** (never `;`).
  - `match` arms are **expressions**, NOT statements: you cannot write bare `.Other(name) -> fail E::Down(name),` or call a `() fallible(E)` method directly inside an arm. Delegate to a value-returning `fallible(E)` helper (`-> self.unknown_backend(name) or raise,`) — or return `Bool` from unit helpers when dispatching `() fallible` calls exhaustively!
- Single-pattern checks:
  ```hale
  if let .NotFound(m) = err { eprintln(m); }
  let .Ok(val) = res else { return fallback; };   // `else` must diverge (return/fail/break/continue)
  ```

## 3. Bindings, Loops & Expressions

- `let x = 1;` (immutable — including struct fields and array elements); `let mut x = 1;` (mutable).
- `if` is an expression: `let next = if a > b { a } else { b };`.
- Empty `if { }` bodies parse-fail — invert the condition or include a comment/statement.
- Loops: `while i < n { ... i = i + 1; }`, `for x in xs { ... }`, or `for i in 0..n { ... }`. `break` and `continue` work normally.
- Negative numbers work normally (`-1`, `-42`) — never write `0 - 1`.
- **No trailing comma in `fn` parameter lists:** Multi-line `fn foo(\n    a: Int,\n)` parse-fails on the trailing comma before `)` (struct literals DO allow trailing commas, `fn` parameter lists do not).
