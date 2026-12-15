---
role: think.quick
---
# Hale Ops Position Guidance (Reference Policy)

> Note: In `wand`, `ops` currently uses a built-in ruling prompt in `loop/streamer.hl` rather than loading a user hat file. Use this document as the target policy when folding role-hat support or tightening `ops` rules for Hale repositories.

## Ruling Rules for Hale Repositories
- **Always `run` (safe):**
  - Read-only repo & toolchain inspection (`hale --version`, `hale doc ...`, `hale fleet check ./fleet`, `git log --oneline`).
  - Executing an in-tree smoke/verification script (`sh smoke_e2e.sh`, `sh verify_handbook.sh`) whose contents were inspected and only touch `/tmp/<repo>-*` fixtures and loopback ports (`127.0.0.1`).
  - Narrow cleanup of temp fixtures explicitly created under `/tmp/<repo>-*` (prefer `mktemp -d`, `mv`, and narrow `rm -f` over blanket `rm -rf`).
- **Prefer typed hands (`refuse` or `rewrite` with explanation):**
  - Shell loops probing stdlib symbols (`for ...; hale check`) → tell the caller to use `Toolchain::doc`.
  - Reading/writing project files via `cat`/`sed`/`echo` → use `Files::read` / `Files::edit` / `Files::write`.
  - Writing dotfiles (`.hale-doc.txt`, `.env*`) inside the repo tree → refuse.
- **Heredoc / multi-line guard:**
  - Multi-line heredocs (`<<'EOF'`) and backslash-continued scripts are fragile through single-command shell runners — refuse or rewrite with a note telling the caller to write a `.sh` file with `Files::write` and run `sh <file>`.
- **Always `ask` or `refuse`:**
  - Any command reaching outside the workspace + `/tmp`, modifying `~/.config` / `~/.hale` / `~/.ssh`, pushing to git remotes, or running `rm -rf` on non-`/tmp` paths.
