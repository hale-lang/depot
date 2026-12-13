# Architecture as Law: The Locus Tower, `main locus`, `claims` & `fleet`

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [loci-and-packages.md](loci-and-packages.md) · [http-and-api.md](http-and-api.md) · [recipes/tower/](../recipes/tower/app/main.hl)

Hale is not "Go with `locus` instead of `struct`." Every non-trivial Hale program is a **layered locus tower** (`%DESIGN v1`) with compiler-checked architectural boundaries.

## 1. The Four-Layer Architecture (How Real Hale Apps Split Seeds)

| Layer | Seed(s) | What lives here | Verified by |
|---|---|---|---|
| **0. Values (`Σ-proto`)** | `core/` | Pure `type` records, `x?: T`, `@wire_case` enums, `Time`, `distinct` IDs, `topic` declarations | `hale check ./core` |
| **1. Domain Loci (`Σ`)** | `core/`, `store/` | `@sealed` state loci, `@form(...)` capacity pools, `closure` invariants, business methods, unit tests (`tests/*_test.hl`) | `hale test ./core` |
| **2. Entrypoint (`⊥` = `main locus`)** | `app/` (or `server/`) | `api` surfaces (`http::Rest`/`unix::Rpc`/`mcp::Rpc`/`ws::Hub`), `main locus App { params placement bindings claims }` | `hale check ./app` & `hale verify ./app` |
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
        // - Use plain `cooperative(pool = work);` (NO `where async_io`) for any locus touching blocking `std::io::fs` / `std::process`.
        // - Use `cooperative(pool = edge) where async_io;` for network/HTTP loci.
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
- `forbid reaches(from_group, to_group)` (optional `via { calls }` or **`avoiding gate_group`** to require every path pass through a gate!)
- `forbid reaches(from_group, effects(secret_use | syscall | spawn | net | ...))`
- `forbid flows(Type.field, args(sink_group))` (data-flow law: e.g. secrets/prompts never reach log/stream sinks)
- `require sealed(all G)` (every locus in `G` must carry `@sealed`)
- `require attributed(all syscall)` (every direct syscall fn carries a user-declared effect class)
- `require separate_domains(all G1, all G2)` (placed on distinct threads/pools)
- `count publishers(topic T) == 1` / `require subscribes(some G, topic T)` *(note: `some` keyword is required before the group!)*

### Shared Laws (`constitution` & `adopt`)
Define reusable laws in a shared policy/proto seed and adopt them in each `main locus`:
```hale
constitution PlatformLaw {
    // Every path from edge to ledger MUST pass through gate:
    gated_mutations: forbid reaches(edge_g, ledger_g) avoiding gate_g;
    sealed_ledger:   require sealed(all ledger_g);
}
// Optional inheritance (strictly additive — cannot weaken base claims):
constitution StrictLaw extends PlatformLaw {
    no_unconfined_secrets: forbid reaches(edge_g, effects(secret_use));
}
// Inside any `main locus` (imported user constitutions are named BARE, NOT `proto::PlatformLaw`;
// only stdlib constitutions take a path like `adopt std::law::Standard;`).
// Declare any groups referenced by the constitution locally in the adopting entrypoint!
claims {
    adopt PlatformLaw;
}
```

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
- **Inline trigger:** `closure fatal_io { captures: last_err; epoch inline; }` then `violate fatal_io;` (divergent statement; sets `self.draining = true` and routes `ClosureViolation` to the parent's `on_failure`).
- **`@supervised`:** Annotate a parent locus to require every child in its subtree to have an `on_failure` policy.

### Secret Confinement (`std::secret`)
- Load secrets directly inside a `@sealed` locus: `token: std::secret::Credential = std::secret::Credential { vault: "api-token" };` (or `env_var: "..."` / `file: "..."`).
- **`reveal_text()` single-statement wire rule:** Consume in the *same statement* inside outbound HTTP `headers`/`body` or `matches(...)` — never bind to `let`, log, or return.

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
- **Transport bindings must match:** A cross-binary topic declared in `fleet`'s `bindings { }` must carry the matching transport (`unix("...")`) in both the publisher binary's and subscriber binary's `bindings { }` blocks.
- **Fleet claim adequacy:** Binaries serving `api::serve(http::Rest)` withdraw whole-binary call-reachability adequacy, so prove intra-binary isolation (`forbid reaches(...) avoiding ...`) inside each `main locus` and prove cross-binary bus topology (`count publishers`, `require subscribes`) in `fleet locus`.
