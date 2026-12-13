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
| Fallback value | `s.parse_int() or -1` | Same type as success; `err: E` is in scope |
| Fallback block | `parse(s) or { return error_resp(400, err.kind); }` | In value position, must return `T` or diverge (`return`, `fail`, `break`, `continue`, `violate`) |
| Propagate | `self.save() or raise;` | Requires enclosing fn to be `fallible(E)` (or compatible union / `@raise` conversion) |
| Translate | `table.get(id) or fail ApiError::NotFound("missing")` | Fails enclosing `fallible(ApiError)` fn |
| Handler fn | `std::io::fs::read_file(p) or handle_io(err)` | Helper `fn(E) -> T` |
| Discard | `std::io::fs::mkdir(dir) or discard;` | Statement position ONLY (never `let x = ... or discard;`) |

- **CRITICAL GOTCHA:** Never write `let _ = fn_returning_unit() or ...;`! A `() fallible(E)` call (like `table.remove(id)`, `fs::write_file(...)`, `fs::rename(...)`) produces no value — call it directly as a statement:
  ```hale
  self.table.remove(id) or fail ApiError::NotFound("not found");
  ```
- **No `fallible(E)` on lifecycle hooks (`birth`/`run`/`dissolve`) or bus handlers** — address fallible calls inside them with `or` or call a helper `fn`.
- **Error union sets & `@raise`:**
  ```hale
  type LoadErr = IoError | ParseError;       // `or raise` auto-wraps into union!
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
