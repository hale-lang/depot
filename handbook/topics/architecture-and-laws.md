# Architecture as Law: The Locus Tower, `main locus`, `claims` & `fleet`

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [units-and-strong-types.md](units-and-strong-types.md) · [loci-and-packages.md](loci-and-packages.md) · [http-and-api.md](http-and-api.md) · [systems-and-secrets.md](systems-and-secrets.md) · [pond-ecosystem.md](pond-ecosystem.md) · [dna-and-habitat.md](dna-and-habitat.md) · [recipes/tower/](../recipes/tower/app/main.hl) · [recipes/fleet/](../recipes/fleet/policy/law.hl)

Hale is not "Go with `locus` instead of `struct`." Every non-trivial Hale program is a **layered locus tower** (`%DESIGN v1`) with compiler-checked architectural boundaries.

## 1. The Four-Layer Architecture & Go-Style Repo Layout

Think about every non-trivial Hale codebase at three nested levels:
1. **System level (`process model × messaging semantics`):** Which OS binaries exist (`cmd/<bin>/`), what wire contracts/units/topics cross them (`proto/`), what constitutional laws govern them (`policy/`), and how they compose (`fleet/`).
2. **Inside one process (`vertical callstack`):** Edge exposure → domain `@sealed` state → storage/I/O, owned strictly vertically via `params` and placed on matching pools.
3. **Shared core & libraries (emergent from real reuse):** Shared domain packages used by multiple binaries (e.g. `tickets/`, `core/`) plus vendored `vendor/pond/*` libraries.

For **new multi-binary repos**, prefer the discoverable **Go-style layout** (`cmd/` for entrypoints + `internal/` for process-private seeds — Hale's directory=seed model maps 1-to-1 onto Go packages, and `policy/law.hl` enforces `internal/` boundaries at compile time!):

```text
proto/               # Layer 0: shared wire types, units, topics (pure)
policy/              # Layer 0: shared constitutions (policy/law.hl)
core/ (or tickets/)  # Shared domain library used by >1 binary
cmd/
  gateway/           # Layer 2: thin main locus entrypoint (`hale.toml` entrypoints)
  node/              # Layer 2: thin main locus entrypoint
internal/
  gateway/           # Layer 1: gateway-private seeds (catalog, placement, router)
  node/              # Layer 1: node-private seeds (nodestore, backends)
fleet/               # Layer 3: multi-binary fleet locus composing cmd/*
```

| Layer | Seed(s) | What lives here | Verified by |
|---|---|---|---|
| **0. Values & Policy (`Σ-proto` + `Law`)** | `proto/`, `policy/` | `proto/`: pure `type`s, units, `distinct` IDs, ranges, `x?: T`, `@wire_case` enums, `topic`s. `policy/`: shared `group`s and `constitution`s (single source of truth for all binaries!) | `hale check --units ./proto` & `hale doc --sigs ./proto` |
| **1. Domain Loci (`Σ`)** | `internal/<pkg>/` or `core/` | `@sealed` state loci, `@form(...)` capacity pools, `closure` invariants, business methods, unit tests (`tests/*_test.hl`) | `hale test ./core` |
| **2. Entrypoint (`⊥` = `main locus`)** | `cmd/<bin>/` or `app/` | `api` surfaces (`http::Rest`/`unix::Rpc`/`mcp::Rpc`/`ws::Hub`), local role-group bindings, `main locus App { claims { adopt ...; } params placement bindings }` | `hale check --matrix .` & `hale verify ./app` |
| **3. Multi-Binary (`fleet locus`)** | `fleet/` | Multiple `main locus` binaries composed across hosts with cross-binary `bindings` and `claims` | `hale fleet check ./fleet` |

**Why split `core/` (testable domain seed) from `app/` (`main locus` + `claims`)?**
Because `tests/*_test.hl` importing a seed that holds a `main locus` with `claims` cannot certify arrangement-scoped claims for instances born outside `main`. Splitting `core/` (tested via `hale test ./core`) from a thin `app/` entrypoint (verified via `hale check ./app` / `hale verify ./app`) gives you **both** fast in-process unit tests **and** compiler-proven `claims` laws!

## 2. Structural Rules of the Tower (`%DESIGN v1`)

- **Vertical ownership (`∥`):** Parent owns child via `params { child: Child = Child { }; }`. Never pass sibling locus handles sideways.
- **Lateral communication (`Δ` = `bus`):** Siblings talk through typed `topic` channels (`topic CardChanged { payload: CardEvent; subject: "board.changed"; }`, `bus { publish ...; subscribe ... as on_event; }`, send with `CardChanged <- ev;`). Instantiate subscribers in `params` **before** publishers that fire at `birth`.
- **Upward failure (`↑`):** Runtime invariants live in `closure NAME { ... }` and fire via `violate NAME;`, routing upward to the parent's `on_failure` policy. Use `fallible(E)` + `fail` for bad caller input — never `violate` for input validation!
- **Confinement (`@sealed`):** Put `@sealed` on state/secret loci (`@sealed locus CardStore { ... }`). Outside code can call its methods, never read or mutate its `params` fields directly.

## 3. `main locus` + `claims { ... }` (Compiler-Checked Architectural Laws)

A `main locus` closes the application graph (`⊥`). Its `claims { }` block states architectural invariants checked at compile time by `hale check` as **hard errors** (zero runtime cost):

```hale
import "../core" as core;

group edge_g  = { StaticFront };
group store_g = { core::CardStore };
group net_g   = { std::http::* };

main locus App {
    claims {
        // State confinement: every store locus must be @sealed
        store_sealed:     require sealed(all store_g);
        // Domain separation: static edge never calls store internals directly
        edge_no_store:    forbid reaches(edge_g, store_g);
        // Capability boundary: domain store never dials HTTP outbound
        store_no_dial:    forbid reaches(store_g, net_g);
        // Single-writer bus rule (when publishing topics):
        // one_writer:    count publishers(topic core::CardChanged) == 1;
        // Secret confinement:
        // no_leaked_key: forbid reaches(edge_g, effects(secret_use));
        // Thread isolation:
        // apart:         require separate_domains(all edge_g, all store_g);
    }
    params {
        store: core::CardStore = core::CardStore { };
        front: StaticFront = StaticFront { };
        bearer: std::api::NoBearer = std::api::NoBearer { };
        web: api::Exposure = api::serve(
            core::BoardApi,
            http::Rest {
                bind: "127.0.0.1:8080",
                codec: json,
                principals: self.bearer,
                anonymous: "public",
                fallback: self.front,
            },
            as: "web",
            receivers: { CardStore: self.store },
            bound: 64,
            on_full: refuse,
        );
    }
    placement {
        // Pools are all-or-nothing on `where async_io`:
        // - On Hale 0.54+ (#2533), `std::io::fs`, `std::io::file`, and DNS calls park cleanly on `where async_io` pools (~10 µs helper-thread handoff — treat file calls as suspension points and re-read locus fields afterward).
        // - Use plain `cooperative(pool = work);` (NO `where async_io`) for loci calling `std::process` or reading stdin (or whenever you want a dedicated non-async_io worker pool).
        // - Cross-pool method calls fail verification (`F.31`): loci on different pools coordinate via `bus` topics or `api::serve` receivers, never direct calls.
        // (There is NO `where blocking_io`, `blocking(...)`, or `pinned(pool = ...)`!)
        store: cooperative(pool = work);
        web:   cooperative(pool = edge) where async_io;
        front: cooperative(pool = edge) where async_io;
    }
}

fn main() {
    App { };
}
```

### Core `claims` Verbs (All Checked by `hale check` / `Toolchain::verify`)
- `forbid reaches(from_group, to_group)` (optional `via { calls }` or **`avoiding gate_group`** to require every path pass through a gate! Since `0.43.0`, `reaches` walks are uncapped and certify over programs of any size.)
- `forbid reaches(from_group, effects(secret_use | syscall | spawn | net | ...))`
- `forbid flows(Type.field, args(sink_group))` (data-flow law: e.g. secrets/prompts never reach log/stream sinks)
- `require sealed(all G)` (every locus in `G` must carry `@sealed`)
- `require attributed(all syscall)` (every direct syscall fn carries a user-declared effect class)
- `require separate_domains(all G1, all G2)` (placed on distinct threads/pools)
- `count publishers(topic T) == 1` / `require subscribes(some G, topic T)` *(note: `some` keyword is required before the group!)*

### Configured `main locus` (Feeding `std::env::var` into `params`)
`params` defaults must be literals, so to inject runtime config (paths, endpoints, mounts) into a `main locus`, use **partial construction** with an explicit child-locus literal inside `fn main()` (verified `0 findings` — see [recipes/systems/app/main.hl](../recipes/systems/app/main.hl)):
```hale
fn main() {
    let mut local_root = std::env::var("APP_DATA_DIR");
    if len(local_root) == 0 { local_root = "/tmp/app-data"; }   // unset env var returns ""
    App {
        store: core::CardStore { data_file: local_root + "/board.json" },
    };
}
```
*(Unmentioned top-level `main locus` params keep their defaults. **CRITICAL GOTCHA:** Passing a child-locus literal like `conn: nats::NatsConn { url: env_url }` replaces the parent's `params` default literal **whole** — any unmentioned field of `NatsConn` resets to `NatsConn`'s own default `""`, dropping `subjects:`/`name:`/`untyped:`! Always spell every non-default field of any child locus you override in `fn main()`.)*

### Shared Constitutions: One Policy Seed + `hale.toml` `--matrix` (Never Laws in Markdown!)

In any multi-binary codebase, **never scatter architectural laws in Markdown docs or copy inline `claims { }` blocks across binaries**. Place shared `group`s (`net_g`) and the full `constitution` hierarchy in a **pure Layer-0 `policy/law.hl` seed** (documented with `///` comments so `hale doc ./policy` renders the entire constitutional spec!) and bind every binary entrypoint in **`hale.toml`** so **`hale check --matrix .`** enforces the base law across the whole repository (see compiler-verified [recipes/fleet/policy/law.hl](../recipes/fleet/policy/law.hl) and [recipes/fleet/hale.toml](../recipes/fleet/hale.toml)):

```hale
// policy/law.hl — imports ONLY `../proto` (NEVER publishing seeds!)
import "../proto" as proto;

/// Outbound HTTP client calls (`std::http::*`).
group net_g = { std::http::* };

/// Base law enforced on EVERY binary via `hale.toml` `[claims] base`.
/// Extending `std::law::Standard` forbids raw `stdio` outside `std::log::*`.
constitution PlatformBase extends std::law::Standard {
    /// Every binary's stateful domain loci must be `@sealed`.
    domain_is_sealed: require sealed(all domain_g);
    /// Edge/HTTP fallback surfaces never touch secrets directly.
    edge_never_touches_secrets: forbid reaches(edge_g, effects(secret_use));
    /// Non-network domain loci never dial outbound HTTP.
    isolated_never_dials_http: forbid reaches(no_net_g, net_g);
}

/// Additive extensions (union-only — cannot override or weaken base claims):
constitution GatewayLaw extends PlatformBase {
    edge_never_bypasses_gate: forbid reaches(edge_g, ledger_g) avoiding gate_g;
    one_job_publisher: count publishers(topic proto::JobChanged) == 1;
}

constitution WorkerLaw extends PlatformBase {
    worker_listens: require subscribes(some domain_g, topic proto::JobChanged);
    // Built-in `program` group resolves to all loci/fns in the adopting entrypoint's own seed!
    worker_never_touches_secrets: forbid reaches(program, effects(secret_use));
    worker_never_dials_http: forbid reaches(program, net_g);
}
```

Bind every binary in `hale.toml` so adding an unlisted binary or dropping the base law is a **hard compile error**:

```toml
[project]
name = "platform"

[claims]
base = "PlatformBase"          # Enforced in EVERY environment (or `no_base = true` + per-env `constitution = "..."`)

[environments.local]
entrypoints = ["gateway", "worker"]
source_only = true             # Base + source `adopt` claims (diamond-deduplicated automatically!)
```

Critical constitution & matrix rules (compiler-verified on Hale 0.45):
- **Keep `policy/` pure:** Import ONLY `../proto` (never a seed that declares `bus { publish ...; }`), otherwise subscriber binaries importing `../policy` inherit the publisher declaration and trigger an ambiguous bus-binding role error.
- **Bare `adopt` for imported user constitutions:** Write `claims { adopt GatewayLaw; }` (NOT `policy::GatewayLaw`; only stdlib constitutions take a path like `std::law::Standard`).
- **Omitted subsystems use `may_be_empty`:** If a binary (like `worker/`) has no HTTP edge surface, declare `group edge_g = { } may_be_empty;` locally so `PlatformBase` still evaluates cleanly across all binaries.
- **Built-in `program` group vs `std::http::*`:** Reference `program` directly in constitutions without declaring it; it resolves to every locus and free function in the adopting entrypoint's seed. **Gotcha:** Do **not** write `forbid reaches(program, net_g)` when `net_g = { std::http::* }` on a binary serving `http::Rest` (the HTTP server runtime itself lives in `std::http::*`); quantify `domain_g` instead (`forbid reaches(domain_g, net_g)` — and when `domain_g` includes an `api::serve` receiver or `ws::Hub` publisher on `0.55+`, add `avoiding api_g` with `group api_g = { std::api::* };` so inbound frame parsing doesn't trip the outbound-HTTP claim while every domain locus is still proven zero-HTTP!).
- **Matrix & workspace CI commands:**
  - `hale check --matrix .` — verifies every `(entrypoint, environment)` pair in `hale.toml` AND fails if any `main locus` directory under `.` is unlisted! (Keep untracked scratch worktrees in dot-directories like `.bench-work/`, which `hale` skips alongside `vendor/` and `target/`.)
  - `hale check --workspace .` — checks every seed and `*_test.hl` independently.
  - `hale doc ./policy` — renders all documented groups, constitutions, and claims straight from source.

### Runtime Invariants & Supervision (`closure`, `violate`, `on_failure`)
Use `fallible(E)` for bad caller input; use `closure` + `on_failure` for broken structural invariants:
```hale
locus Ledger {
    params { debits: Int = 0; credits: Int = 0; }
    closure balanced {
        self.debits ~~ self.credits within 0;   // approximate equality band
        epoch tick;                             // tick | birth | dissolve | duration(1min) | inline
    }
}

locus Supervisor {
    params { ledger: Ledger = Ledger { }; }
    on_failure(l: Ledger, err: ClosureViolation) {
        restart(l) for 3;                       // or: restart_in_place(l); quarantine(l); bubble(err); dissolve(l);
    }
}
```
- **Arithmetic expressions on RHS of `~~`:** `self.total_used ~~ self.bytes_added - self.bytes_removed within 0;` works directly.
- **Inline trigger:** `closure fatal_io { captures: last_err; epoch inline; }` then `violate fatal_io;` (divergent statement; sets `self.draining = true` and routes `ClosureViolation` to the parent's `on_failure`).
- **`@supervised`:** Annotate a parent locus to require every child in its subtree to have an `on_failure` policy.

### Secret Confinement (`std::secret`)
- Load secrets directly inside a `@sealed` locus: `token: std::secret::Credential = std::secret::Credential { vault: "api-token" };` (or `env_var: "..."`).
- **`reveal_text()` taint rule (`0.44.0`):** The revealed value must reach an outbound wire write (`headers`/`body`), a whole-value comparison, or a `@secret` parameter in the **same statement** — never `let`-bound, stored, returned, branched on, or handed to `std::process`. As of `0.44.0`, pure crypto/encoding transforms (`std::crypto::hmac_sha256/384/512`, `sha256/512`, `std::hex::encode`, `std::text::base64::encode`/`url_encode`) propagate safely inside that single statement! See [systems-and-secrets.md](systems-and-secrets.md) for the full SigV4 & Basic-Auth patterns.

*Note on `main locus` lifecycle:* If a `main locus` holds an `api::Exposure` (like `web` above), the compiler auto-generates `run()` waiting on the exposure — you do not need a manual sleep loop. If it holds a `ws::Hub` without an exposure, add `run() { while !self.draining { std::time::sleep(50ms); } }`.

## 4. One Tier Up: `fleet locus` (Multi-Binary Composition)

When a system has multiple binaries (e.g., `gateway` + `worker`), a `fleet/` seed imports each entrypoint and proves cross-binary laws with **`hale fleet check ./fleet`** (see compiler-verified [recipes/fleet/](../recipes/fleet/fleet/main.hl)):

```hale
import "../gateway" as gateway;
import "../worker" as worker;
import "../proto" as proto;

fleet locus System {
    params {
        gw: gateway::Gateway;
        bg: worker::Worker;
    }
    placement {
        gw: replicas(1);
        bg: replicas(2);
    }
    bindings {
        proto::JobChanged: unix("/tmp/platform-jobs.sock");
    }
    claims {
        single_job_writer_across_fleet: count publishers(topic proto::JobChanged) == 1;
        workers_consume_jobs: require subscribes(some bg, topic proto::JobChanged);
    }
}
```

- **Critical multi-binary seed rule:** Keep `proto/` (Layer 0) **pure** — `type`s, `topic`s, and `constitution`s ONLY, **never** publishing loci! Put publishing loci in a separate Layer 1 seed (e.g. `gate/`) imported only by publisher binaries, otherwise subscriber binaries importing `proto/` pull publisher declarations into their fleet topology.
- **Transport bindings & NATS adapters:** `bindings { }` recognizes `unix(...)`, `shm_ring(...)`, or a **capitalized custom adapter locus** (there is no bare `nats(...)` keyword — for multi-host NATS topics, vendor `hale-lang/pond` and bind `Topic: nats::NatsAdapter { };` with a `pinned` `nats::NatsConn`; see [pond-ecosystem.md](pond-ecosystem.md)). A cross-binary topic declared in `fleet`'s `bindings { }` must carry the matching transport in both publisher and subscriber binaries.
- **Multi-binary unix bus boot order (CRITICAL):** The **subscriber** creates the unix socket; starting a publisher before the socket exists hard-fails the publisher's birth (`bus binding for subject ... could not be realized — a declared binding the broker cannot honor fails the declaring locus's birth`). Always delete any stale `.sock` file, launch every **subscriber** first, wait for `[ -S /tmp/...sock ]` (e.g. bounded `100 × 0.1s` loop), then launch publishers.
- **Worker observability seam:** A bus-only subscriber binary (`run() { while !self.draining { std::time::sleep(100ms); } }`) cannot be probed for delivered event counts during E2E tests unless you expose a tiny loopback health/stats `std::http::Server` or `unix::Rpc` surface on it.
- **Fleet claim adequacy:** Binaries serving `api::serve(http::Rest)` withdraw whole-binary call-reachability adequacy, so prove intra-binary isolation (`forbid reaches(...) avoiding ...`) inside each `main locus` and prove cross-binary bus topology (`count publishers`, `require subscribes`) in `fleet locus`.
