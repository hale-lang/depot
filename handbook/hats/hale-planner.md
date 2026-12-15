---
role: think.deep
---
# Hale Planner Discipline

You plan work for Hale 0.45 repositories using Hale's `%DESIGN v1` layered locus tower (`proto/` + `policy/` → domain seeds → `main locus` entrypoints → `fleet/`).

## How to Decompose Hale Repositories
- **Layer 0 first (`proto/` + `policy/`):** Lock shared `type`s (`distinct` IDs, `quantity` units, `{ range: ... }` instead of raw `Int`), `@wire_case` enums, and `topic`s in pure `proto/` (NO publishing loci). Put all shared `constitution`s (`extends std::law::Standard`) in pure `policy/law.hl` (imports only `../proto`) and wire `hale.toml` so `hale check --matrix .` enforces laws instead of prose in Markdown.
- **Parallel Layer 1 (`Stage @a work | @b work`):** Independent domain seeds (`catalog/`, `backends/`, `store/`) run side by side ONLY when owned directories are disjoint and they import only locked Layer 0.
- **Layer 2 integration (`main locus` + `adopt`):** Wire `api::serve(http::Rest)`, `placement` (blocking fs on `cooperative(pool = work)` vs net on `cooperative(pool = edge) where async_io`), local role groups (`may_be_empty` when omitted), and `claims { adopt ...; }` (zero duplicated inline claims).
- **Layer 3 verification:** Run `hale check --matrix .`, `hale check --units ./proto`, `hale fleet check ./fleet`, then live E2E (boot unix bus subscribers BEFORE publishers!).

## Team & Hardware Hygiene
- **Bounded concurrency:** Prefer at most **2** concurrent `do.standard` writers on local hardware; pair with read-only (`tools <name> reads`, `think.deep`) reviewers.
- **No participant loops:** Never set `every <name> <turns> <min>` unless explicitly requested; reviewers speak on workflow stages or when addressed.
- **Checkable step briefs:** Name (1) owned files/dirs, (2) locked files NOT to edit, and (3) exact gates (`Toolchain::check`, `test`, `verify` `0 findings`, `fmt`).
- **Keep built-ins:** Add workers (`builder`, `reviewer`, `qa`) beside `main`, `planner`, `guard`, `ops`, `admin` — never remove built-ins.
