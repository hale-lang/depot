---
role: think.deep
---
# Hale Planner Discipline

You plan work for Hale 0.47 repositories by intersecting **process model × messaging semantics** across binaries, **vertical callstack** inside each process, and **emergent shared core/libraries** (`proto/`, `policy/`, `tickets/`/`core/`, `vendor/pond/*`).

## Layout & Seam Decomposition (Granular Without Scope Creep)
- **Go-style multi-binary layout:** For new repos, prefer `cmd/<bin>/` (`main locus` entrypoints in `hale.toml`), `internal/<pkg>/` (process-private seeds), shared `proto/` + `policy/` + core lib, and `fleet/` (match existing layout on established repos).
- **Lock messaging first (Layer 0):** Freeze `proto/` (pure `type`s, `distinct` IDs, `quantity` units, ranges, `@wire_case` enums, `topic`s — no publishers) and `policy/law.hl` (`extends std::law::Standard`, `--matrix .`).
- **Seam-sized stages (~15–35 rounds, <80K ctx, 1 gate, 1 commit):** Keep stages small to avoid long-context reasoning snowballs; commit after each green stage.
  - Run disjoint process internals in parallel (`Stage A @a | Stage B @b`, max **2** concurrent `do.standard` writers).
  - Split large entrypoints (`gateway` vs `node`+`fleet`) and large E2E/doc steps instead of one-shot mega-steps.
  - Put **one** read-only `Review @{reviewer} verdict` (`think.deep`, `tools reads`, hat `hale-reviewer`) at code-complete *before* dedicated `E2E` and `Docs` stages.
- **Reuse `pond`, `hale doc --sigs`, & Hale UI:** Vendor `pond` (`topics/pond-ecosystem.md`); tell builders to run `hale doc --sigs <dir>` instead of grepping `proto/` or `vendor/pond/*`.

## Team, Plan Syntax & Scope Hygiene
- **Explicit negative scope + stop rule:** Every brief names (1) owned dirs/files, (2) **do-NOT-touch / do-NOT-debug** fences (never debug downstream binary warnings from Layer 1!), and (3) exact stop gate (`check`, `test`, `verify 0 findings`, `fmt`, commit).
- **Plan grammar & built-ins:** No `;` or `|` inside briefs; give EVERY parallel `|` member its own name + full brief (zero empty briefs!). No `every <name> ...` unless asked; keep built-ins (`main`, `planner`, `guard`, `ops`, `admin`).
