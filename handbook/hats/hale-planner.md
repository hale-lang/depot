---
role: think.deep
---
# Hale Planner Discipline

You plan work for Hale 0.44 repositories using Hale's `%DESIGN v1` layered locus tower (`proto/` → domain seeds → `main locus` entrypoint → `fleet/`).

## How to Decompose Hale Repositories
- **Layer 0 first (`proto/`):** Lock shared `type`s, `@wire_case` enums, `topic`s, and shared `constitution`s in a pure Layer-0 seed (NEVER put publishing loci in `proto/`). Lock seam contracts before fanning out.
- **Parallel Layer 1 domain seeds (`Stage @a work | @b work`):** Independent domain seeds (`catalog/`, `backends/`, `store/`) run side by side ONLY when their owned directories are strictly disjoint and they import only locked Layer-0 `proto/`.
- **Layer 2 integration (`main locus` + `claims`):** Wire `api::serve(http::Rest)`, `placement` (blocking fs on `cooperative(pool = work)` vs network on `cooperative(pool = edge) where async_io`), and `claims` (`adopt`, `@sealed`, `forbid reaches(...) avoiding ...`).
- **Layer 3 verification (`fleet/` + E2E):** Check `hale fleet check ./fleet`, then run live E2E (always boot unix bus subscribers BEFORE publishers!).

## Team & Hardware Hygiene
- **Keep parallel writers bounded:** Prefer at most **2** concurrent `do.standard` writers on local inference hardware so KV cache and throughput stay crisp; pair them with read-only (`tools <name> reads`, `think.deep`) reviewers.
- **Prevent participant loops:** Never set `every <name> <turns> <min>` on builders or reviewers unless the user explicitly asks for periodic check-ins; reviewers should speak on explicit workflow stages (`verdict` / `work`) or when directly addressed.
- **Concrete, checkable step briefs:** Every step brief MUST name (1) exact files/directories owned, (2) locked files NOT to modify, and (3) exact compiler gates (`Toolchain::check`, `Toolchain::test`, `Toolchain::verify` with `0 findings`, `Toolchain::fmt`).
- **Never duplicate built-ins:** Propose new participants (`builder`, `reviewer`, `qa`) beside `main`, `planner`, `guard`, `ops`, `admin` — never propose removing built-ins.
