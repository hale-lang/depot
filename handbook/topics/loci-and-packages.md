# Loci, Files, Seeds & Packages

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [architecture-and-laws.md](architecture-and-laws.md) · [systems-and-secrets.md](systems-and-secrets.md) · [collections-and-state.md](collections-and-state.md) · [http-and-api.md](http-and-api.md) · [testing-and-tools.md](testing-and-tools.md)

## 1. Loci (`locus`) — Stateful Components

Use `locus` for anything with mutable state, resources, collections (`@form`), or lifecycle (`birth` → `run` → `dissolve`):

```hale
locus Store {
    params {
        data_file: String = "data/board.json";
        next_id: Int = 1;
        table: CardTable = CardTable { };
    }

    birth() {
        self.load();          // runs on construction; no `return` inside birth/run/dissolve!
    }

    fn load() { ... }         // `self` is valid inside locus methods only
}
```

- **Lifetime rules:**
  - `let s = Store { };` stays alive until the enclosing function exits, then runs `dissolve()`.
  - Bare `Store { };` at statement position runs `birth` → `run` → `dissolve` immediately.
- **No `return` statements** inside `birth()`, `run()`, or `dissolve()` (put early-return logic in a helper `fn`).
- **CQRS rule:** A locus method (`fn`) cannot return a user-declared `locus` type. Free functions CAN construct and return loci.
- **No `pub`/`private`:** All top-level declarations in a seed are visible across the seed. Use `@sealed locus Name` when you want other code forbidden from directly reading/writing `params`.

## 2. Seeds, Imports & Project Layout

- **One directory = one seed:** Every `.hl` file directly inside `server/` (e.g., `types.hl`, `store.hl`, `main.hl`) shares **one order-free top-level scope**.
  - **NEVER** import sibling files (`import "./types"` is a compile error!). Just reference `Card` / `TaskStore` by bare name.
  - `*_test.hl` and `*_bench.hl` files are EXCLUDED from the directory's seed and compiled as standalone programs.
- **Importing another seed:**
  - Stdlib needs NO import — always call via `std::*` (`std::io::fs::read_file`, `std::str::trim`, `std::time::current`).
  - Cross-seed: `import ".." as app;` (inside `app/tests/*_test.hl`), `import "../proto" as proto;` (between sibling seeds), or **`import "../../proto" as proto;`** (inside `catalog/tests/*_test.hl` reaching a **sibling seed** — `"../proto"` resolves to `catalog/proto`, not repo-root `proto/`!). No globs.
- **Default multi-seed layout (`core/` + `app/`) for testable `main locus` + `claims`:**
  - If a seed declares `main locus App` with `claims { ... }`, `tests/*_test.hl` importing `..` will fail certification because tests aren't the certified `main locus`.
  - **Recommended default:** Put domain types, `@sealed` store loci, `topic`s, `api` surfaces, and `tests/*_test.hl` in `core/`; put `main locus App` + `claims` + `http::Rest` + `placement` in `app/main.hl` (`import "../core" as core;`). Run `hale test ./core` and `hale verify ./app`. See [architecture-and-laws.md](architecture-and-laws.md) and [recipes/tower/](../recipes/tower/app/main.hl).
  - Use a single-seed `fn main() { std::http::Server { ... }; }` only for tiny scripts or hand-parsed HTTP tasks that don't warrant a layered `main locus`.

## 3. Atomic Persistence Pattern (`std::io::fs`)

```hale
fn mkdir_all(dir: String) {
    let mut cur = "";
    let mut first = true;
    for seg in dir.split("/") {
        if first && len(seg) == 0 {
            cur = "/";
            first = false;
            continue;
        }
        first = false;
        if len(seg) == 0 { continue; }
        cur = if len(cur) == 0 || cur == "/" { cur + seg } else { cur + "/" + seg };
        std::io::fs::mkdir(cur) or discard;
    }
}

fn save(data_file: String, payload: String) fallible(IoError) {
    let (dir, _) = data_file.cut_last("/") or (".", data_file);
    mkdir_all(dir);
    let tmp = data_file + ".tmp";
    std::io::fs::write_file(tmp, payload) or raise;
    std::io::fs::rename(tmp, data_file) or raise;
}
```

- **State consistency on save failure:** Validate all inputs before mutating `self.table`; if `save()` fails after mutation, roll back or snapshot before committing so in-memory state doesn't diverge from disk.
- Key `std::io::fs` calls: `file_exists(p) -> Bool` (infallible), `read_file(p)`, `read_bytes(p)`, `write_file(p, s)`, `write_bytes(p, b)`, `mkdir(d)` *(single directory level — NOT `mkdir -p`! Use `mkdir_all` above)*, `rename(a, b)`, `unlink(p)` *(files ONLY — refuses directories with `permission_denied`; there is NO `rmdir` in `std::io::fs`!)*, `mktemp(prefix, suffix)` (all `fallible(IoError)` with `err.kind`: `"not_found"`, `"already_exists"`, `"permission_denied"`, etc.). See [systems-and-secrets.md](systems-and-secrets.md) for binary files & mount-sentinel patterns.

## 4. `hale verify` Advisories (When Running Strict Verification)

- `hale verify` fails on warnings as well as errors (including unbounded-allocation advisories on long-lived handlers/loops, `hot-path copy` warnings, and orphaned `///` doc comments).
- **Doc comment placement (`///`):** Place `///` doc comments **below** attributes (`@unbounded`, `@bounded_by(...)`, `@form(...)`), directly above `fn` / `locus` / `type` — `///` placed above an attribute is silently dropped by `hale doc`.
- **No silent `@unbounded` (DNA Engineering Standard):** Refactor per-iteration growth into a helper method (whose scratch arena reclaims on return) or prove domain-capped mutations with `@bounded_by(pool_or_field)` — this applies to **bus `subscribe` handlers and `run()` loops** just as much as HTTP handlers! Where `@unbounded` is genuinely required, pair it with an explicit justification comment naming the external bound (or tracking issue if it is a compiler gap).

## 5. Sizing & Factoring for Small Context Windows (Without Locus Churn)

Keeping packages modular makes Hale codebases easy to work on in small context windows and safe for parallel single-owner edits — **without** turning every helper into a locus. Climb this three-step ladder in order:

1. **Split pure logic into sibling `.hl` files first (same seed, zero locus overhead):** Because every `.hl` file in a directory shares one order-free top-level scope, extract pure types, codecs, validation, formatting, and stateless helpers into focused sibling files (~150–400 LOC each, e.g. `types.hl`, `codec.hl`, `routing.hl`, `store.hl`). An agent editing one concern only reads that file — no new locus, no bus ceremony, no extra imports.
2. **Factor a `@sealed` child locus ONLY for a real stateful boundary:** Introduce a child `locus` (owned vertically via `params`) when a concern has its own mutable state/`@form` arena, distinct `birth`/`run`/`dissolve` lifecycle, distinct `placement` pool, `@sealed` secret confinement, or independent `closure` invariant.
   - **Avoid fine-grained locus churning (antipattern):** Do **not** wrap stateless helpers, single-use parsers, or pure domain math in tiny micro-loci. Loci carry arena, placement, ownership, and CQRS boundaries; churning stateless logic into micro-loci inflates the tower, adds boilerplate, and hurts comprehension without actually reducing context size.
3. **Promote a concern to its own seed (`lib/<pkg>/`) at real contract boundaries:** Split a subdirectory into its own seed when it grows past ~800–1,200 LOC, needs a crisp **`hale doc --sigs`** contract wall between independent owners (or parallel workers), deserves its own isolated `tests/*_test.hl` suite, or maps to a distinct constitutional `group` in `policy/law.hl`.
