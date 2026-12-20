# Testing, Toolchain & Looking Up Stdlib Docs

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [loci-and-packages.md](loci-and-packages.md) · [recipes/crud/tests/crud_test.hl](../recipes/crud/tests/crud_test.hl)

## 1. How to Look Up Any Package or Stdlib Signature (NEVER Brute-Force Probe!)

The `hale` compiler has **built-in, live signature headers (`--sigs`, `0.47.0+`) and stdlib documentation** for both local/vendored seeds (`proto/`, `vendor/pond/*`) and every `std::*` module:

- **FIRST-LINE PACKAGE HEADER (`hale 0.47.0+`):** Run **`hale doc --sigs`** before `grep`-ing or chunk-reading any sibling seed or `vendor/pond/*` library! It emits a compact `.hl`-style signature outline (zero prose, ~2.4–5× smaller) **including compiler-generated surfaces** (`// generated: BackendKind::parse(s) -> BackendKind` infallible vs `fallible(ParseError)`, `has_*` optional fields, and `@form` methods):
```sh
hale doc --sigs ./proto                     # compact header for a local seed (55 lines!)
hale doc --sigs ./vendor/pond/realtime/nats # compact header for a vendored pond library
hale doc --sigs --stdlib std::time          # compact 15-line stdlib signature outline
```
- **Inside `wand` (`Toolchain::doc` — zero shell calls for `std::` and handbook topics!):**
  - `Toolchain::doc { }` — lists all stdlib modules
  - `Toolchain::doc { topic: "std::json" }` — lists all signatures in `std::json`
  - `Toolchain::doc { topic: "std::str::cut_last" }` — full entry for one symbol
  - `Toolchain::doc { topic: "parse_int" }` — searches every stdlib module
- **Full CLI docs (`hale 0.53.0+` `#2529`):** Covers every `std::*` module AND built-in language/transport surfaces (`ws::Hub`, `udp::Hub`, `http::Rest`, `http::Rpc`, `mcp::Rpc`, `grpc::Rpc`, `unix::Rpc`, `api::serve`, `@repo`, `@form` ring_buffer/hashmap/heap/lru_cache/vec/set with exact return types, `takeover_raw`, `std::http::Server`/`Handler`/`Response`):
```sh
hale doc ws::Hub                   # built-in surface fields, rules & runnable example
hale doc ring_buffer               # @form synthesized methods with exact return types
hale doc takeover_raw              # std::http::Response wire & HEAD details
hale doc std::json                 # one stdlib module (all entries with prose)
hale doc std::str::cut_last        # one stdlib symbol (full signature + effects)
hale doc --stdlib parse_int        # keyword search across stdlib (nearest first)
hale doc --stdlib --json split     # structured JSON output for tools/scripts
```
*(An unknown `std::<ns>::<name>` in `hale check` also lists same-namespace functions sharing a word with your guess!)*

- **NEVER** write shell `for n in ...; hale check q.hl` guessing loops, **NEVER** search `~/.local/` or run `strings` on binaries, and **NEVER** dump `hale doc --stdlib` into a dotfile like `.hale-doc.txt` (dotfiles trigger `guard` security refusals!).
- Common stdlib helpers & error structs you won't even need to look up:
  - `std::env::var(name) -> String` (returns `""` if unset)
  - `std::process::pid() -> Int`
  - `IoError { kind: String; errno: Int; path: String; detail: String; }`
  - `JsonError { kind: String; field: String; }`
  - `ParseError { kind: String; input: String; }`
- One `hale doc --stdlib` query gives you every exact function name, parameter type, return type, fallibility, and effect class in <100ms.
- You can also run `hale doc ./server` to inspect docs for any local seed.

## 1.5 Writing Idiomatic `///` Docs & Self-Documenting Schemas

Treat `///` doc comments as part of the public contract — `hale doc`, `hale doc --sigs`, `hale api export`, and `hale describe` read them directly from source so humans, downstream consumers, and agents never have to guess field meanings or read prose README tables that drift:

- **Document public surfaces with `///`:** Attach `///` comments to every public `type`, record field, `enum` + variant, `locus`, `params` field, `fn`, `api` surface, `topic`, `group`, and `constitution`.
- **Isolate config & wire schemas in a pure seed:** For JSON `--config` records, protocol types, or public data models, keep the `type`/`enum` definitions in a dedicated pure seed (e.g., `proto/` or `config/`), document every field and default with `///`, and use typed `@wire_case(snake)` enums instead of undocumented bare `String`s. Then `hale doc ./config` (full prose) and `hale doc --sigs ./config` (compact signature header) serve as the single, compiler-checked reference.
  ```hale
  /// How a query's output is delivered before a turn.
  @wire_case(snake)
  type QueryInto = enum {
      /// Interpolate output into `{name}` in the hat prompt.
      Prompt,
      /// Stage files in the workspace at `dest`; `{name}` gets only a short receipt.
      Workspace,
  };
  ```
- **Keep internal helpers off the public outline (`__`):** Because Hale has no `pub`/`private` keyword, prefix package-internal helpers or types with `__` when you want `hale doc --sigs` to omit them and keep the public header tight.
- **No orphaned `///` comments:** `hale verify` fails on any `///` not immediately attached to a declaration — use plain `//` for file headers, section banners, and inline implementation notes.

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

- **Place tests in `seed/tests/*_test.hl`:** import the parent seed via `import ".." as core;` and any sibling seed via **`import "../../proto" as proto;`**.
- Each `*_test.hl` is a standalone program with `fn main()`.
- **SILENT STDOUT ON PASS:** A passing test MUST exit `0` and print **nothing to `stdout`** (`eprintln(...)` to stderr is allowed for debug logs).
- **`hale test` sandbox capabilities (know before writing tests!):**
  - **Allowed:** `std::io::fs` read/write/rename/unlink of files, `mkdir`, in-process loci, `std::process::pid()`.
  - **Not available:** `std::process::run` is **denied** inside `hale test` (`IoError kind=not_found`), and `std::io::fs` has **no `rmdir`** (`unlink` refuses directories with `permission_denied`). Clean up all payload **files** in `dissolve()`, never shell out to `rm` from a test; empty temp roots are swept by the enclosing harness.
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
- **In-process HTTP & RPC testing:** Test declarative `api` surfaces via **`std::api::test::Rpc`** (DNA standard; see `hale doc std::api::test::Rpc`), and use `FakeModel` / `RecordedModel` tapes instead of live LLM calls. For raw `std::http::Handler` loci, construct `let api = app::Api { ... };` and call `api.handle(std::http::Request { method: "POST", path: "/api/...", body: r#"..."# })` directly — no ports, no sleeps, deterministic and instantaneous.

## 4. Agent Shell Hygiene (`Ops::exec`)

- **Never send heredocs (`<<'EOF'`) or multi-line scripts to `Ops::exec`:** multi-line heredocs can be swallowed silently. Write a `.sh` file via `Files::write` and run `sh script.sh`, or use a clean single-line command.
- **Avoid blanket `rm -rf`:** prefer `mktemp -d`, `mv` (e.g., renaming a mount sentinel away to simulate an unmount and moving it back), and narrow `rm -f` on specific files you created.
- **Iterate with the compiler, not shell math:** `Toolchain::check` / `Toolchain::test` takes ~150ms — get `.hl` onto disk early instead of burning multiple rounds checking constants in Python/bash before writing code.

## 5. Operational CLI (Surfaces, Observation, Replay & Benchmarks · `Hale 0.46.0`)

Beyond `check` / `test` / `verify` / `build` / `fmt` / `doc`, the `hale` CLI ships built-in operational tools for live services and CI contract locks:

| Command | Purpose |
|---|---|
| `hale api export --surface <S> [--out <dir> \| --check <dir>] <seed>` | Export (or CI-diff with `--check`) a surface's OpenAPI, JSON Schema, MCP manifest, `.proto`, description, and digest into `spec/` |
| `hale api client --surface <S> --lang hale\|ts\|js [--out <f> \| --check <f>] <seed>` | Generate (or CI-check for drift) a digest-verified Hale, TypeScript, or zero-build JSDoc JS client |
| `hale api import <openapi\|mcp> --as <N>` / `hale api drift <seed>` | Import an external `api NAME from openapi\|mcp` surface and detect upstream contract drift |
| `hale describe <sock\|endpoint>` | Inspect a running `unix:<path>` or `http://host:port` exposure's members and schemas (`--json`, `--bearer`) |
| `hale call <sock\|endpoint> <Member::fn> [<json>]` | Invoke one RPC on a running exposure (`--bearer`, `--digest`, `--raw`) |
| `hale watch <ws://hub> <topic>` | Subscribe to a live `ws::Hub` topic stream and print frames as they arrive |
| `hale admin <endpoint> [--port <n>] [--token <t>]` | Spin up a zero-code local admin page over any running exposure's description |
| `hale run --observe[=<port>] <seed>` / `hale iris` | Run with `LOTUS_OBS=1` and attach the embedded observer (`:8787`) or inspect topology drift (`hale iris inspect`) |
| `hale replay <rec> <seed> --diff [--json]` | Deterministic replay of a `LOTUS_OBS_RECORD` tape (`--feed` to re-run against changed code) |
| `hale bench [dir] [-run <substr>] [--json]` | Run `*_bench.hl` `bench_*` functions with structured latency/throughput stats |
| `hale deploy render <path>` | Render a program's `placement` as Docker Compose or Kubernetes YAML (never deploys) |
| `hale model diff <a> <b>` | Semantic diff of two `--dump-topology` artifacts (`--json` \| `--text`) |
