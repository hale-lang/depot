# Hale Agent Handbook (`v3.6.0` · `Hale 0.47.0`)

A compact, compiler-verified knowledge base that replaces missing Hale training data for coding agents (`wand`, `hale mcp`, or external LLM harnesses).

Every `.hl` recipe in this directory is compiled, unit-tested, formatted, unit-audited, fleet-checked, and `hale verify`-gated (`0 findings`) against the live `hale 0.47.0` toolchain via [verify_handbook.sh](verify_handbook.sh).

---

## 1. Three-Tier Context Architecture

Agents should **never** load the whole handbook at once. Content is split into three progressive-disclosure tiers:

| Tier | File(s) | Token Budget | When to load |
|---|---|---:|---|
| **Tier 0 — Always-on Hat** | [HAT.md](HAT.md) *(builder)*<br>[hats/hale-planner.md](hats/hale-planner.md)<br>[hats/hale-reviewer.md](hats/hale-reviewer.md)<br>[hats/hale-ops.md](hats/hale-ops.md) | `<= 1,600` tok<br>`<= 600` tok<br>`<= 600` tok<br>`<= 500` tok | Injected into the agent's system prompt (`hat`) on every Hale session. Contains `%DESIGN v1` worldview, idiomatic defaults, and top instant-fail gotchas. |
| **Tier 1 — Root Index** | [HANDBOOK.md](HANDBOOK.md) · [index.json](index.json) | ~2,500 tok | Read once per task or queried programmatically via `index.json` (`keywords` + `links`) to route to 1–2 relevant topics. |
| **Tier 2 — On-Demand Topics & Recipes** | [topics/](topics/) (`15` focused nodes)<br>[recipes/](recipes/) (`6` verified projects) | ~700–1,800 tok each | Loaded selectively on demand (`Toolchain::doc` with `hale:<topic>`, or `Files::read` of a single topic / recipe). |

---

## 2. Folding Into `hale` & `wand`

The layout maps 1-to-1 onto `wand`'s embedded primer generator (`wand/hands/primer.sh`) and can be consumed identically by `hale doc --hat` / `hale mcp`:

| Handbook source | Harness / Compiler target | Notes |
|---|---|---|
| [HAT.md](HAT.md) *(fenced ` ```markdown ` block)* | `wand/hands/primer/hat.md` (`HALE_PRIMER`) or `~/.config/wand/hats/hale.md` | Extract the fenced block (`extract_fenced_block: true` in [index.json](index.json)); prepend YAML frontmatter (`role: do.standard`) when installing as a standalone `wand` hat. |
| `hats/hale-{planner,reviewer,ops}.md` | `~/.config/wand/hats/hale-{planner,reviewer,ops}.md` | Ship with `role:` frontmatter ready for direct copy (`extract_fenced_block: false`). |
| `topics/<name>.md` | `wand/hands/primer/topics/<name>.md` (`Toolchain::doc { topic: "hale:<name>" }`) | Filenames match `hale:<name>` identifiers directly (e.g. `hale:pond-ecosystem`, `hale:units-and-strong-types`). |
| `recipes/tower/` & `recipes/fleet/` | `wand/hands/primer/{tower,fleet}/` (`hale:tower`, `hale:fleet`) | Complete, compiling multi-seed reference architectures. |
| [index.json](index.json) | Machine manifest for automated discovery / CI | Lists `schema_version`, `handbook_version`, `hale_version`, every hat + token cap, every topic (`id`, `path`, `keywords`, `links`), and every recipe + CI check matrix. |

---

## 3. Verification Gate (Run Before Every Commit / Compiler Bump)

```sh
HALE_BIN=/path/to/hale sh handbook/verify_handbook.sh
```

[verify_handbook.sh](verify_handbook.sh) enforces four automated checks and exits non-zero on any failure:

1. **Manifest & token budgets:** Every file in [index.json](index.json) exists and every hat fits inside its `max_approx_tokens` ceiling (`ceil(chars / 4)`).
2. **Relative link integrity:** Every non-URL markdown link across `README.md`, `HANDBOOK.md`, all hats, and all topics resolves on disk.
3. **Live compiler verification of all 6 recipes:** Runs `hale fmt --check`, `hale check`, `hale check --units`, `hale check --matrix`, `hale test`, `hale verify` (**0 findings**), and `hale fleet check`.
4. **Version stamp:** Prints `ALL HANDBOOK GATES GREEN (v<handbook_version> · Hale <hale_version>)`.

When bumping `hale` to a new minor release:
1. Run `sh handbook/verify_handbook.sh` against the new `hale` binary to catch any syntax/law/stdlib drift in the 6 recipes.
2. Check `hale/CHANGELOG.md` and `hale doc --stdlib` for breaking or additive changes and fold them into the relevant `topics/*.md` + `HAT.md` (keeping `HAT.md <= 1,600` tokens).
3. Bump `handbook_version` and `hale_version` in [index.json](index.json), [HANDBOOK.md](HANDBOOK.md), [HAT.md](HAT.md), and [verify_handbook.sh](verify_handbook.sh), then re-run `verify_handbook.sh`.
