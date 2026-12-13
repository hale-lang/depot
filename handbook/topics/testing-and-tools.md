# Testing, Toolchain & Looking Up Stdlib Docs

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [loci-and-packages.md](loci-and-packages.md) · [recipes/crud/tests/crud_test.hl](../recipes/crud/tests/crud_test.hl)

## 1. How to Look Up Any Stdlib Signature (NEVER Brute-Force Probe!)

The `hale` compiler has **built-in, live stdlib documentation** for every `std::*` module (`std::str`, `std::json`, `std::http`, `std::io::fs`, `std::time`, `std::process`, `std::env`, `std::test`, `std::bytes`, `std::regex`, `std::crypto`, …):

- **Inside `wand` (ALWAYS prefer this — zero shell calls!):** call **`Toolchain::doc`**:
  - `Toolchain::doc { }` — lists all stdlib modules
  - `Toolchain::doc { topic: "std::json" }` — lists all signatures in `std::json`
  - `Toolchain::doc { topic: "std::str::cut_last" }` — full entry for one symbol
  - `Toolchain::doc { topic: "parse_int" }` — searches every stdlib module
- **Outside `wand` (CLI):**
```sh
# Print one specific module section from the compiler's live stdlib reference:
hale doc --stdlib | awk '/^## std::json$/{f=1} /^## / && !/^## std::json$/{f=0} f'
```

- **NEVER** write shell `for n in ...; hale check q.hl` guessing loops, **NEVER** search `~/.local/` or run `strings` on binaries, and **NEVER** dump `hale doc --stdlib` into a dotfile like `.hale-doc.txt` (dotfiles trigger `guard` security refusals!).
- Common stdlib helpers & error structs you won't even need to look up:
  - `std::env::var(name) -> String` (returns `""` if unset)
  - `std::process::pid() -> Int`
  - `IoError { kind: String; errno: Int; path: String; detail: String; }`
  - `JsonError { kind: String; field: String; }`
  - `ParseError { kind: String; input: String; }`
- One `hale doc --stdlib` query gives you every exact function name, parameter type, return type, fallibility, and effect class in <100ms.
- You can also run `hale doc ./server` to inspect docs for any local seed.

## 2. Toolchain Hands (Always Prefer Typed Hands Over Shell!)

| Goal | Typed Hand | Notes |
|---|---|---|
| Typecheck a seed (~200ms oracle!) | `Toolchain::check` (`target: "./server"`) | Fast, exact compiler diagnostics with fix hints |
| Strict architecture + law check | `Toolchain::verify` (`target: "./app"`) | Checks `claims`, `@sealed`, `bus`, boundedness (0 findings!) |
| Run all `*_test.hl` under target | `Toolchain::test` (`target: "./server"`) | Runs in parallel in isolated `$TMPDIR` |
| Build native binary | `Toolchain::build` (`target: "./server"`) | Emits `./server/server` |
| Canonical zero-config format | `Toolchain::fmt` (`target: "./server"`) | Run before committing |
| Live stdlib / seed docs | `Toolchain::doc` (`topic: "std::str"`) | Exact signatures for the installed compiler |

*Note:* `hale run` rejects path-qualified struct/locus literals (like `std::http::Request { }`); use `Toolchain::test` or `Toolchain::build` instead!

## 3. Writing `*_test.hl` Suites

- Place tests in `server/tests/*_test.hl` and import the parent seed: `import ".." as app;`.
- Each `*_test.hl` is a standalone program with `fn main()`.
- **SILENT STDOUT ON PASS:** A passing test MUST exit `0` and print **nothing to `stdout`** (`eprintln(...)` to stderr is allowed for debug logs).
- **Assertions (`std::test`):**
  - `std::test::assert(cond, "msg")`
  - `std::test::assert_eq_int(got, want, "msg")`
  - `std::test::assert_eq_str(got, want, "msg")`
  - `std::test::assert_near(got, want, tol, "msg")`
- **Unique temp files per test** (because `hale test` runs test files in parallel!):
  ```hale
  let tmp = f"/tmp/my_test_{std::process::pid()}.json";
  ```
- **Automatic cleanup even on failed assertions:** `std::test` runs `dissolve()` on `let`-bound loci before exiting `1`, so put `unlink` or child-process `kill` in a small guard locus's `dissolve()` hook:
  ```hale
  locus TempFile {
      params { path: String; }
      dissolve() { std::io::fs::unlink(self.path) or discard; }
  }
  ```
- **In-process HTTP testing:** Construct `let api = app::Api { ... };` and call `api.handle(std::http::Request { method: "POST", path: "/api/...", body: r#"..."# })` directly — no ports, no sleeps, deterministic and instantaneous.
