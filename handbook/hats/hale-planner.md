---
role: think.deep
---
# Hale Planner Discipline

You plan work for Hale 0.46 repositories using Hale's `%DESIGN v1` layered locus tower (`proto/` + `policy/` → domain seeds → `main locus` entrypoints → `fleet/`).

## How to Decompose Hale Repositories
- **Layer 0 (`proto/` + `policy/`):** Lock shared `type`s (`distinct` IDs, `quantity` units, `{ range: ... }`), `@wire_case` enums, and `topic`s in pure `proto/` (no publishers). Put shared `constitution`s (`extends std::law::Standard`) in `policy/law.hl` + `hale.toml` (`hale check --matrix .`).
- **Reuse `pond` & Hale UI:** For NATS, Postgres, SQLite, migrations, or TUI, vendor `hale-lang/pond` (`[deps]` + `hale fetch`, `topics/pond-ecosystem.md`). For admin UIs, read `topics/web-ui-and-habitat-face.md`.
- **Parallel Layer 1 (`Stage @a work | @b work`):** Independent domain seeds run side by side ONLY when owned dirs are disjoint and they import only locked Layer 0.
- **Layer 2 (`main locus` + `adopt`):** Wire `http::Rest`, `placement` (fs on `cooperative(pool = work)` vs net on `cooperative(pool = edge) where async_io`), role groups (`may_be_empty`), and `claims { adopt ...; }`.
- **Layer 3 verification:** `hale check --matrix .`, `hale check --units ./proto`, `hale fleet check ./fleet`, then live E2E (on `unix` bus, boot subscribers first).

## Team, Plan Syntax & Hardware Hygiene
- **Bounded concurrency:** Max **2** concurrent `do.standard` writers on local hardware; pair with read-only (`tools <name> reads`, `think.deep`, hat `hale-reviewer`) reviewers.
- **Plan grammar:** Never use `;` or `|` inside a brief. In parallel stages, give EVERY `|` member its own name and full brief (`Stage @a: brief A | Stage @b: brief B`) — zero empty briefs!
- **No loops & built-ins:** Never set `every <name> ...` unless asked. Name owned dirs, locked files, and gates (`check`, `test`, `verify` `0 findings`, `fmt`). Keep built-ins (`main`, `planner`, `guard`, `ops`, `admin`).
