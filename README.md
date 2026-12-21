# `depot` — Object Storage for the Hale Ecosystem

> **Depot (pre-1.0) — a control-plane gateway and per-host storage nodes, joined by one-time HMAC-signed presigned transfer URLs and a NATS placement auction, plus a declarative operator admin plane (`DepotApi` rows at `/admin/v1/{status,nodes,activity}` and `/admin/v1/routes*` carrying `requires: [admin]`, enforced by `OperatorBearer` + `AdminRoles`), admin-configured payload routing (typed `RoutingRule` CRUD + explain dry-run that decouple a semantic `payload_kind` from the active storage plane), a mounted `ws::Hub` live feed at `/admin/v1/ws`, Prometheus `/metrics`, a single-origin static SPA UI with a `/routes` operator view, and a `[dna]` Habitat organism manifest — built in Hale's `%DESIGN v1` layered locus tower with compiler-proven architectural laws.**

`depot` serves two intentional purposes at once:

1. **The architectural seed & future direction for object storage in the Hale ecosystem** — unifying heterogeneous
   local, mounted-share, and cloud object storage behind a single typed, quota-enforced, policy-routed control
   plane and independent storage-node binaries (the same way a unified model gateway wraps heterogeneous LLM
   backends behind one clean contract).
2. **A long-term training, evaluation, and stress-testing ground for Hale coding models, prompts, and agent
   harnesses** — a real 12-seed, 2-binary Hale workspace (an 8-seed unit-test matrix: `proto`, `lib/tickets`,
   `lib/catalog`, `lib/backends`, `lib/placement`, `lib/router`, `lib/nodestore`, `lib/admin`) with compiler-verified `claims`,
   `hale verify` (`0 findings`), `hale fleet check`, and a live 2-node NATS E2E suite designed
   to benchmark models, harvest language/handbook friction, and stress-test multi-agent workflows.

---

## 1. Why `depot` Exists (Ecosystem Direction)

In local-first and hybrid clusters (workstations, home/lab mounted shares, and cloud object buckets), applications
shouldn't care whether bytes live on NVMe, an NFS/SMB share, or a cloud object store — nor should a silently
unmounted share ever trick a service into filling the host's root disk.

`depot` establishes the Hale-native pattern for infrastructure storage services:

- **Control plane and storage capacity are separate binaries.** The **gateway** (`apps/gateway/`) owns bucket/object
  metadata, quotas and ticket signing; the **storage node** (`apps/node/`) owns the storage drivers and the blob bytes.
  The gateway never touches a blob and never dials HTTP outbound (`gateway_domain_never_dials_http`): clients
  upload and download **directly** against the node through one-time presigned URLs the gateway mints.
- **One typed surface, three storage tiers:** `Local` (hot local disk), `Mount` (warm mounted share with mandatory
  mount-sentinel liveness checks and same-mount atomic staging to prevent `EXDEV` and root-disk leaks), and
  `Object` (cold/remote object store with native AWS SigV4 signing and `std::secret::Credential` taint isolation).
- **Architecture enforced by one shared constitution, not Markdown prose:** every isolation and confinement
  boundary lives in a single Layer-0 policy seed ([`policy/law.hl`](./policy/law.hl), rendered via
  `hale doc ./policy`) and is enforced across every binary entrypoint by [`hale.toml`](./hale.toml) +
  **`hale check --matrix .`**, alongside `hale verify` (`0 findings`) and `hale fleet check`.
- **Compile-time units & bounded domain types:** byte quotas, sizes, deltas, counters, and mirror priorities use
  Hale's compile-time `ByteCount` (`quantity Int in B`, `100MiB`, `0KiB`), `ItemCount`, `PriorityLevel`
  (`1..=10`), and native `Duration` — audited in CI with `hale check --units ./proto`.
- **Lateral decoupling across binaries over NATS:** the gateway and independent storage-node binaries
  (`gw-0 -> nd-0, nd-1`) share only pure Layer-0 `proto/` and `policy/` seeds — zero shared database locks or
  direct coupling — and talk over the vendored `hale-lang/pond` `realtime/nats` transport
  (`nats::NatsConn` + `nats::NatsAdapter` bindings). With no `unix` socket, **gateway and nodes boot in any
  order** and nodes join or leave at will. The node subscribes to purge blobs and queue replication work; the
  former `replicator/` seed is gone, its duties folded into `lib/nodestore/`.
- **Placement auctions, not static routing:** `POST /api/uploads` scatters a `proto::PlacementBidReq`
  over NATS (`depot.placement.bid`) to every live node and gathers `proto::PlacementBid` replies on a fresh
  reply inbox for a short window; the pure scorer `proto::choose_winning_bid` picks the most available
  headroom (ties: fewest in-flight transfers, then lexicographic `node_id`). Each bidding node takes a
  short-lived hold in its bounded `ReservationTable` (`@form(hashmap)` keyed by `auction_id`) — tentative on
  bid, upgraded on award, released by every loser at once, pruned on expiry. The gateway's `NodeDirectory`
  remembers each winning `node_id -> transfer_url`, so downloads always target the exact node holding the blob.
  With `DEPOT_NATS_URL` unset the auctioneer is disabled and the router keeps its static `node_id` / `node_url`
  fallback, which keeps broker-less unit tests green.
- **One gateway origin, a declarative operator plane, and a face for `hale habitat`:** the `lib/admin/` seed
  carries the two auth seams the admin surface names — `OperatorBearer` (a `std::api::BearerSource`, the exact
  `Authorization: Bearer <token>` gate), `AdminRoles` (a `std::api::RoleSource` for the role `admin`), plus
  `StaticUi` (pure static file resolver with path-traversal rejection) and `DepotMetrics` (Prometheus text
  exposition). The admin plane is **declarative, not hand-routed**: `api DepotApi` declares the rows
  `GET /admin/v1/status`, `GET /admin/v1/nodes` and `GET /admin/v1/activity`, plus the six `/admin/v1/routes*`
  routing rows, all with `requires: [admin]`, and the
  gateway's single `http::Rest` exposure names `principals: OperatorBearer` and `roles: AdminRoles` — so the
  compiler enforces the gate (`403` for an anonymous caller, `401` for a bad bearer, `200` for an operator
  bearer). The one live feed is the mounted `ws::Hub` at `/admin/v1/ws`, whose `proto::AdminActivity` binding
  carries the same `requires: [admin]`, `bound: 64`, `on_full: drop_old`. `DepotFallback` is what is left
  outside the RPC surface — **only** `GET /healthz`, `GET /metrics` and the `StaticUi` SPA — and it holds zero
  auth or secret handles. A single-origin zero-build operator console (`ui/`) is served when
  `DEPOT_UI_DIR=./ui`. `hale.toml` carries the `[dna]` organism manifest so Depot runs both standalone and
  inside a Habitat.
- **Admin-configured payload routing (`routing-v1`):** `proto::RoutingRule` (predicates `bucket`,
  `key_prefix`, `content_type_prefix`, `payload_kind`, `min_size` / `max_size`; target `backend`,
  `storage_class`, `preferred_node`; `priority` 1..10 with `enabled`) is a declarative admin resource:
  `api DepotApi` carries six more `requires: [admin]` rows — `GET/POST /admin/v1/routes`,
  `GET/PATCH/DELETE /admin/v1/routes/{id}` and `POST /admin/v1/routes/explain` — backed by a bounded
  `RouteTable` in the catalog (journalled snapshots, `409` duplicate id, `422` invalid predicates/sizes).
  Resolution is pure and deterministic (`proto::resolve_route`: lowest priority wins, ties break on the
  lexicographically smallest rule id, disabled rules are skipped, fallback is `matched: false` with
  `reason: "bucket default"`), so `POST /admin/v1/routes/explain` is a true dry run. An upload's
  `payload_kind` is a **semantic** label that never names a backend: the live rule set decides the plane,
  `preferred_node` pins the bidder (`proto::choose_winning_bid_for` in the auction path, `NodeDirectory`
  when the auctioneer is off), and the committed `ObjectMeta` records the `payload_kind` and the
  `routed_by` rule while keeping its own `backend` / `node_url` — so cutting a payload kind over to a
  different plane leaves every object already committed on the old one downloadable. The operator console
  draws the rule table, the new-rule form and the Explain dry-run at `/routes`.

---

## 2. Architecture (`%DESIGN v1` Layered Multi-Binary Tower)

```text
Layer 0 (pure Σ-proto)  proto/        Compile-time units (`ByteCount`), bounded ranges (`ItemCount`,
                                      `PriorityLevel`), `@wire_case` enums, `x?: T`, presigned ticket wire
                                      records (`UploadTicketReq/Resp`, `CommitNotice`, `DownloadTicketResp`,
                                      `NodeStats`), placement auction wire records (`PlacementBidReq`,
                                      `PlacementBid`, `PlacementAwarded`, `BidReply`), routing wire records
                                      (`RoutingRule`, `CreateRoutingRule`, `PatchRoutingRule`,
                                      `RoutingRuleList`, `RouteExplainReq`, `RouteDecision`), SHA-256,
                                      canonical signing payloads, the pure scorers `choose_winning_bid` /
                                      `choose_winning_bid_for` and the routing resolver `resolve_route` /
                                      `rule_matches` / `validate_rule_id` / `validate_payload_kind`, and the
                                      topics `ObjectChanged`, `PlacementAward`, `BidRequested`, `BidOffered`
                        policy/       Shared architectural constitutions (`DepotBase extends std::law::Standard`
                                      -> `DepotGatewayLaw`, `DepotNodeLaw`) + shared `net_g`

Layer 1 (domain Σ)      lib/tickets/  @sealed TicketSigner (HMAC-SHA256 via `std::secret::Signer`),
                                      @sealed TicketGate (signer + single-use UsedTickets LRU), RFC 3986
                                      upload/download URL builders, commit receipts
                        lib/catalog/  @sealed BucketCatalog (@form(hashmap) buckets, objects & the bounded
                                      RouteTable, @form(vec) journal, `ByteCount` conservation closure,
                                      atomic save, route CRUD + journalling)
                        lib/backends/ @sealed LocalBackend, @sealed MountBackend (sentinel + .staging/),
                                      @sealed ObjectBackend (AWS SigV4 + `std::secret::Credential`);
                                      string AND binary (`put_bytes`/`get_bytes`) I/O
                        lib/placement/ @sealed Auctioneer — the NATS scatter-gather placement auction
                                      (`NatsClient` + `new_inbox()`, bounded 32-bid window, `bid_window_ms`),
                                      the ONE publisher of `proto::PlacementAward`
                        lib/router/   @sealed StorageRouter (@form(lru_cache) meta + idempotency + pending-route
                                      caches, auctioneer, bounded `NodeDirectory` (node_id -> transfer_url),
                                      quota gate before mint, live routing rules (`list/create/get/patch/
                                      delete/explain`), preferred_node pinning, on_failure restart,
                                      bus publisher, api DepotApi)
                        lib/nodestore/ @sealed NodeEngine (three drivers, TicketGate, AuditRing ring buffer,
                                      ReplicationQueue heap, bounded `ReservationTable` holds, ObjectChanged /
                                      PlacementAward subscriber) + @sealed NodeHttp (`std::http::Handler`:
                                      /healthz, /node/stats, /u/:ticket_id, /d/:ticket_id)
                        lib/admin/    @sealed OperatorBearer (BearerSource bearer gate), @sealed AdminRoles
                                      (RoleSource for role admin), @sealed StaticUi (SPA static resolver,
                                      traversal-safe), @sealed DepotMetrics (Prometheus exposition)

Layer 2 (binaries ⊥)    apps/gateway/ main locus DepotGateway (`adopt DepotGatewayLaw`, http::Rest +
                                      roles:/principals:/hubs: + fallback:, one `GatewayFront` edge locus,
                                      nats::NatsAdapter bindings, 127.0.0.1:8095, ZERO backends import)
                        apps/node/    main locus StorageNode (`adopt DepotNodeLaw`, std::http::Server with
                                      NodeHttp on 127.0.0.1:8096, pinned `NatsConn` + `NatsBidder`,
                                      nats::NatsAdapter bindings — boots in any order)

Layer 3 (Multi-Σ)       fleet/        fleet locus DepotFleet (1× gateway + 2× node over NATS,
                                      verified end-to-end by `hale fleet check ./fleet`)
```

### Seed Inventory

| Seed | Layer | Key Hale Constructs | Gate |
|---|---|---|---|
| `proto/` | 0 (`Σ-proto`) | `ByteCount` (`quantity Int in B`), `ItemCount`, `PriorityLevel`, `@wire_case(snake)`, `x?: T`, ticket + auction + routing wire records (`RoutingRule`, `RouteDecision`, …), four `topic`s, `choose_winning_bid` / `choose_winning_bid_for`, `resolve_route` / `rule_matches` / `validate_rule_id` / `validate_payload_kind`, SHA-256 + canonical payloads | `hale check --units` · `hale test` |
| `policy/` | 0 (`Law`) | `DepotBase extends std::law::Standard`, `DepotGatewayLaw`, `DepotNodeLaw`, shared `net_g` | `hale doc ./policy` · `hale check --matrix .` |
| `lib/tickets/` | 1 (`Σ`) | `@sealed`, `std::secret::Signer`, `@form(lru_cache)` single-use tickets, RFC 3986 URL builders | `hale check` · `hale test` |
| `lib/catalog/` | 1 (`Σ`) | `@sealed`, `@form(hashmap)` (`BucketTable`, `ObjectTable`, bounded `RouteTable`), `@form(vec)`, `ByteCount` `closure`, atomic JSON save, route CRUD + journalling | `hale check` · `hale test` |
| `lib/backends/` | 1 (`Σ`) | `@sealed`, mount sentinel, `.staging/` rename, binary `put_bytes`/`get_bytes`, AWS SigV4 (`reveal_text()` + `std::hex::encode`) | `hale check` · `hale test` |
| `lib/placement/` | 1 (`Σ`) | `@sealed`, `nats::NatsClient` + `new_inbox()`, bounded bid window, `proto::PlacementAward` publisher, broker-less `enabled()` fallback | `hale check` · `hale test` |
| `lib/router/` | 1 (`Σ`) | `@sealed`, `@form(lru_cache)` (`MetaCache`, `IdemCache`, `PendingRouteCache`), bounded `NodeDirectory`, auction-before-mint, `on_failure`, `bus publish`, `api DepotApi` (no drivers), live rule resolution on upload/multipart, `preferred_node` pinning | `hale check` · `hale test` |
| `lib/nodestore/` | 1 (`Σ`) | `@sealed`, `@form(ring_buffer)`, `@form(heap)` (`Duration`), bounded `ReservationTable` holds, `bus subscribe`, `std::http::Handler` (`body_bytes`, raw response) | `hale check` · `hale test` |
| `lib/admin/` | 1 (`Σ`) | `@sealed` `OperatorBearer` (`BearerSource`), `@sealed` `AdminRoles` (`RoleSource`, role `admin`), `@sealed` `StaticUi` (SPA fallback, traversal `400`), `@sealed` `DepotMetrics` (`std::metrics::Registry` Prometheus text) | `hale check` · `hale test` |
| `apps/gateway/` | 2 (`Σ.root`) | `main locus`, `adopt DepotGatewayLaw`, `http::Rest` (`roles:`, `principals:`, `hubs:`) + `fallback:` (`/healthz`, `/metrics`, `StaticUi` + `takeover_raw`), declarative `DepotApi` admin rows with `requires: [admin]`, one `GatewayFront` edge locus, `nats::NatsAdapter` bindings, pinned `NatsConn` | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `apps/node/` | 2 (`Σ.root`) | `main locus`, `adopt DepotNodeLaw`, `std::http::Server`, pinned `NatsConn` + `NatsBidder`, `nats::NatsAdapter` bindings | `hale check --matrix .` · `hale verify` (`0 findings`) |
| `fleet/` | 3 (`Multi-Σ`) | `fleet locus`, `replicas(1)` + `replicas(2)`, `nats::NatsAdapter` bindings, cross-binary fleet `claims` | `hale fleet check ./fleet` |

### Compiler-Proven Shared Constitution (`policy/law.hl`)

Architectural laws are defined **once** in [`policy/law.hl`](./policy/law.hl) and bound to every binary entrypoint
in [`hale.toml`](./hale.toml) (`[environments.depot]` enforces `DepotBase`, which extends `std::law::Standard`).
Neither `apps/gateway/main.hl` nor `apps/node/main.hl` duplicates inline claims; inspect the rendered constitution straight
from source with:

```sh
hale doc ./policy
hale check --matrix .
```

### Habitat Organism Manifest (`[dna]` in `hale.toml`)

`hale.toml` declares Depot as a Habitat-ready organism alongside its environments and fleets, so the service runs
both standalone and plugged into `hale habitat`:

```toml
[dna]
needs = ["nerves"]
brings = ["broker"]
toolchain = "v0.53.0"

[dna.ui.admin]
label = "depot admin"
service = "gateway"
path = "/"
login = "operator-token"

[dna.secrets.operator-token]
kind = "drawn"
readers = ["gateway"]
person = "read"

[dna.host.node]
platforms = ["linux", "macos"]
root = false
inputs = ["id", "api_url"]
api_service = "gateway"
service = "depot-node-{id}"
install = ["sh", "apps/node/install.sh", "install", "--id", "{id}", "--gateway", "{api_url}"]
uninstall = ["sh", "apps/node/install.sh", "uninstall", "--id", "{id}", "--gateway", "{api_url}"]
```

`[dna.host.node]` is the Habitat per-host node declaration: an operator opens the gateway's admin UI, adds a node
host (`id`, `api_url`), and Habitat runs the install argv — which delegates to `apps/node/install.sh`. That script
supports `install` / `uninstall`, `--id`, `--gateway`, `--nats`, `--port`, `--public-url`, `--local-root`,
`--mount-dir`, `--capacity-bytes`, `--home`, `--keep-data`, and a `--plan` dry-run that prints the exact actions
and mutates nothing (all flags accept both `--flag value` and `--flag=value`):

```sh
# Inspect what an install would do — no host mutation, exit 0
sh apps/node/install.sh install --id smoke-1 --gateway http://127.0.0.1:8095 --plan
# Apply it: stages <home>/bin/depot-node, a 0600 depot-node.env and a run.sh launcher
sh apps/node/install.sh install --id smoke-1 --gateway http://127.0.0.1:8095
# Tear it down (SIGTERM via the pidfile, then remove the home; --keep-data keeps the roots)
sh apps/node/install.sh uninstall --id smoke-1 --gateway http://127.0.0.1:8095
```

`[dna.ui.admin]` points Habitat at the gateway's single origin (`/`), and `[dna.secrets.operator-token]` names the
`gateway` as the one reader of the vault slot `HALE_SECRET_OPERATOR_TOKEN`. The gateway's `@sealed`
`admin::OperatorBearer` holds the operator bearer as `std::secret::Credential { env_var: "DEPOT_OPERATOR_TOKEN", vault: std::env::var("HALE_SECRET_OPERATOR_TOKEN") }` — the credential is resolved inside the sealed locus and never copied into a `String` binding or passed on a command line (see `docs/dna/standard`, *Secrets*). With neither `DEPOT_OPERATOR_TOKEN` nor a Habitat vault slot configured, the admin plane stays in dev mode (`auth_required: false`); once either is set, `/admin/v1/*` is bearer-gated.

### DNA Architectural Engineering Standard (`spec/` Contracts, Secret Confinement, Bounds)

Depot is held to the DNA Architectural Engineering Standard on Hale `v0.53.0`:

- **Committed contract bundle (`spec/`):** `hale api export --surface DepotApi --out spec ./apps/gateway`
  generates the gateway's `api` surface as OpenAPI, MCP, JSON Schema, `.proto`, `.description.json` and a
  `DIGEST`, all committed under [`spec/`](./spec). CI checks it never drifts with
  `hale api export --surface DepotApi --check spec ./apps/gateway` (run by `smoke_e2e.sh`).
- **Secret confinement:** the operator bearer is confined to `@sealed` loci via `std::secret::Credential`
  (`env_var` `DEPOT_OPERATOR_TOKEN`, `vault` `HALE_SECRET_OPERATOR_TOKEN`); there is **no `--operator-token` CLI
  flag** and no `String` binding that carries secret text — the startup line reports only a boolean
  `auth_required`. `DepotFallback` (the `http::Rest` `fallback:` handler) holds **zero** auth or secret handles:
  the bearer and role checks belong to the `principals:` / `roles:` seams the exposure names, and the exported
  `spec/` bundle carries the `requires: [admin]` + role `admin` declarations.
- **Declarative admin surface:** `/admin/v1/{status,nodes,activity}` and the six `/admin/v1/routes*` routing
  rows are `api DepotApi` rows with `requires: [admin]`, and the mounted `ws::Hub` names the same role on its
  `proto::AdminActivity` binding. There is no hand-rolled admin router and no SSE endpoint: the redundant
  `/admin/v1/events` stream is removed and `/admin/v1/ws` is the single live feed.
- **Zero bare `@unbounded`:** every bounded allocation the analyzer flags is either moved into a per-iteration
  scratch helper or carries an explicit `@bounded_by(<input>)` proof, so `hale verify` reports `0 findings` on
  both `apps/gateway` and `apps/node` and no bare `@unbounded` remains anywhere in `apps/`, `lib/`, `proto/`,
  `policy/` or `fleet/`.

### Vendored NATS Transport (`[deps] pond`)

The cross-binary bus is **not** hand-rolled: `hale.toml` pins `pond` (`hale-lang/pond`, `realtime/nats`) and
`hale fetch` writes `hale.lock` plus `vendor/pond/` (git-ignored). `lib/placement/`, `apps/gateway/`, `apps/node/` and `fleet/`
import `vendor/pond/realtime/nats` for `nats::NatsClient` (the auctioneer's scatter-gather with `new_inbox()`),
`nats::NatsConn` (the pinned connection that drains `NatsOutbound` and dispatches inbound subjects back onto the
local bus) and `nats::NatsAdapter` (the transport binding in each `bindings { }` block). Unit tests use
`nats::NatsFake`, so `hale test` needs no broker.

---

## 3. Quickstart: Verify, Build & Run

### Run Every Compiler Gate & Unit Test Suite

```sh
# 0. Fetch the vendored NATS transport (`[deps] pond` in hale.toml -> vendor/pond)
hale fetch

# 1. Verify the shared constitution matrix across every entrypoint + audit compile-time units
hale check --matrix .
hale check --units ./proto

# 2. Typecheck & unit-test all Layer 0/1 seeds (silent stdout on pass; no broker needed)
hale test ./proto
hale test ./lib/tickets
hale test ./lib/catalog
hale test ./lib/backends
hale test ./lib/placement
hale test ./lib/router
hale test ./lib/nodestore
hale test ./lib/admin

# 3. Strict architecture & law verification (MUST report 0 findings)
hale verify ./apps/gateway
hale verify ./apps/node

# 4. Build native binaries
hale build ./apps/gateway
hale build ./apps/node

# 5. Verify multi-binary fleet topology & cross-binary claims (gw-0 -> nd-0, nd-1 over NATS)
hale fleet check ./fleet

# 6. Verify the Hale Agent Handbook recipes, units, matrix & hat token budgets
sh handbook/verify_handbook.sh

# 7. Export / check the committed gateway contract bundle (spec/)
hale api export --surface DepotApi --out spec ./apps/gateway
hale api export --surface DepotApi --check spec ./apps/gateway
```

### Run the Live Fleet Locally (NATS broker, any boot order)

The cross-binary bus is NATS (`nats::NatsAdapter`), so there is **no unix socket and no boot order**: start a
broker, then the gateway and any number of storage nodes in whatever order suits you.

```sh
# 1. A NATS broker (any local/remote one; the smoke suite boots an ephemeral Docker one)
docker run --rm -d -p 127.0.0.1:4222:4222 nats:2.11-alpine

# 2. Prepare local storage roots and a simulated mount share with sentinel
mkdir -p /tmp/depot-local /tmp/depot-mount
touch /tmp/depot-mount/.depot-mounted

# 3. Start the control-plane gateway (HTTP API, admin plane, /metrics and static UI on 127.0.0.1:8095)
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_CATALOG_FILE=/tmp/depot-catalog.json \
DEPOT_NATS_URL=nats://127.0.0.1:4222 \
DEPOT_NODE_ID=node-1 \
DEPOT_NODE_URL=http://127.0.0.1:8096 \
DEPOT_OPERATOR_TOKEN="$OP_TOKEN" \
DEPOT_UI_DIR=./ui \
./apps/gateway/gateway &

# 4. Start a storage node (it bids in the placement auction and holds reservations)
DEPOT_TICKET_SECRET="$SECRET" \
DEPOT_NATS_URL=nats://127.0.0.1:4222 \
DEPOT_NODE_ID=node-1 \
DEPOT_NODE_PORT=8096 \
DEPOT_NODE_PUBLIC_URL=http://127.0.0.1:8096 \
DEPOT_NODE_CAPACITY_BYTES=1073741824 \
DEPOT_GATEWAY_URL=http://127.0.0.1:8095 \
DEPOT_LOCAL_ROOT=/tmp/depot-local \
DEPOT_MOUNT_DIR=/tmp/depot-mount \
./apps/node/node &
```

Both binaries read `DEPOT_TICKET_SECRET` through `std::secret::Signer` — the same key signs and verifies the
one-time transfer tickets and the node's commit receipts.

**CLI flags (they beat the matching `DEPOT_*` env var, which beats the certified default):**

```sh
./apps/gateway/gateway --help      # usage, exit 0
./apps/node/node --help

# Boot strictly from flags; an empty flag value switches the subsystem off
./apps/gateway/gateway --bind 127.0.0.1:8095 --ui ./ui --catalog /tmp/depot-catalog.json \
  --nats nats://127.0.0.1:4222
./apps/node/node --port 8096 --node-id node-1 --public-url http://127.0.0.1:8096 \
  --gateway-url http://127.0.0.1:8095 --local-root /tmp/depot-local --mount-dir /tmp/depot-mount \
  --capacity-bytes 1073741824 --nats nats://127.0.0.1:4222
```

Both `--flag value` and `--flag=value` are accepted. **The operator bearer is never a flag**: it is confined to
the gateway's `@sealed` `admin::OperatorBearer` and read from `DEPOT_OPERATOR_TOKEN` or the Habitat vault slot
(`HALE_SECRET_OPERATOR_TOKEN` under `HALE_VAULT_DIR`), so no secret enters `argv` or a `String` binding. Each
binary emits exactly one non-secret `msg=startup …` log line (gateway: `bind`, `nats`, `catalog`, `ui_enabled`,
`auth_required`; node: `port`, `node_id`, `nats`, `public_url`, `gateway_url`, `local_root`, `mount_dir`,
`capacity_bytes`) — the operator token and the ticket HMAC key are never printed. `SIGTERM`/`SIGINT` drains both
binaries cleanly (`dissolve()` stops the gateway's `ws::Hub`) and logs `shutdown complete` before exiting 0.

| Gateway flag | Env | Default |
|---|---|---|
| `--bind` | `DEPOT_BIND` | `127.0.0.1:8095` |
| `--nats` | `DEPOT_NATS_URL` | `nats://127.0.0.1:4222` (empty disables NATS) |
| `--catalog` | `DEPOT_CATALOG_FILE` | `/tmp/depot-catalog.json` |
| `--ui` | `DEPOT_UI_DIR` | unset (empty disables the static UI) |
| `--node-id` / `--node-url` | `DEPOT_NODE_ID` / `DEPOT_NODE_URL` | `node-1` / `http://127.0.0.1:8096` |
| *(no flag)* | `DEPOT_OPERATOR_TOKEN` (or vault `HALE_SECRET_OPERATOR_TOKEN`) | unset (admin plane stays in open dev mode) |

| Node flag | Env | Default |
|---|---|---|
| `--port` | `DEPOT_NODE_PORT` | `8096` |
| `--nats` | `DEPOT_NATS_URL` | `nats://127.0.0.1:4222` (empty disables NATS) |
| `--node-id` | `DEPOT_NODE_ID` | `node-1` |
| `--public-url` | `DEPOT_NODE_PUBLIC_URL` | `http://127.0.0.1:<port>` |
| `--gateway-url` | `DEPOT_GATEWAY_URL` | `http://127.0.0.1:8095` |
| `--local-root` / `--mount-dir` | `DEPOT_LOCAL_ROOT` / `DEPOT_MOUNT_DIR` | `/tmp/depot-local` / `/tmp/depot-mount` |
| `--capacity-bytes` | `DEPOT_NODE_CAPACITY_BYTES` | `1GiB` (a non-positive or unparseable value refuses to boot) |

**Environment variables:**

| Variable | Binary | Meaning |
|---|---|---|
| `DEPOT_NATS_URL` | gateway, node | NATS broker URL (default `nats://127.0.0.1:4222`); an empty value disables the auctioneer and keeps the static `node_id` / `node_url` fallback |
| `DEPOT_NODE_PUBLIC_URL` | node | The base URL a node advertises in its `PlacementBid` (default `http://127.0.0.1:<port>`), so the gateway mints transfer URLs straight at it |
| `DEPOT_NODE_CAPACITY_BYTES` | node | Advertised capacity in bytes (default `1GiB`); a non-positive or unparseable value refuses to boot rather than quietly advertising `1GiB` |
| `DEPOT_NODE_PORT` / `DEPOT_NODE_ID` / `DEPOT_GATEWAY_URL` | node | Listen port (default `8096`), node identity (default `node-1`), commit-receipt target (default `http://127.0.0.1:8095`) |
| `DEPOT_LOCAL_ROOT` / `DEPOT_MOUNT_DIR` | node | Local disk root and mounted-share root (defaults `/tmp/depot-local`, `/tmp/depot-mount`) |
| `DEPOT_CATALOG_FILE` / `DEPOT_NODE_URL` | gateway | Catalog snapshot path and the static fallback node URL used when no broker is configured |
| `DEPOT_OPERATOR_TOKEN` | gateway | Env-var source for the operator bearer: read only inside the sealed `admin::OperatorBearer` (`std::secret::Credential { env_var: … }`), never into a `String` binding and never as a CLI flag. Unset/empty means dev mode (`auth_required: false`, admin endpoints answer openly) |
| `HALE_SECRET_OPERATOR_TOKEN` | gateway | Habitat vault slot name holding the operator token; when set, `OperatorBearer` resolves it through `std::secret::Credential { vault: … }` (`$HALE_VAULT_DIR/<slot>`, default `~/.cache/hale/vault/<slot>`) and `/admin/v1/*` is bearer-gated |
| `HALE_VAULT_DIR` | gateway | Vault root the credential resolves slots under (default `~/.cache/hale/vault`; in `docker-compose.yml` it is the read-only mount `/run/depot/no-vault` from `./deploy/no-vault`, an empty checked-in directory) |
| `DEPOT_UI_DIR` | gateway | Directory holding the static SPA. Set `DEPOT_UI_DIR=./ui` to serve the checked-in operator console (`/` -> `index.html`, `/styles.css`, `/app.js`); unset/empty disables the static UI (every non-API path `404`s). `/assets/*` is still served immutable for a built bundle |
| `DEPOT_TICKET_SECRET` | gateway, node | The shared HMAC key, read directly by `std::secret::Signer` |

### Run the Cluster with Docker Compose (One Command, No Hardcoded Secrets)

`docker-compose.yml` is standalone **and** Habitat graft-ready: gateway `:8095`, `node-1` `:8096` and `node-2`
`:8097` with named volumes and healthchecks; NATS is opt-in under the `broker` profile; and `.env.example`
documents every knob — no production secret is committed (the operator token is `${DEPOT_OPERATOR_TOKEN:-}` and
unset means dev mode). The operator bearer is never passed on a command line: it reaches the gateway only as an
env var or as a vault slot the sealed `admin::OperatorBearer` reads itself.

```sh
cp .env.example .env                    # optional; every value has a documented default
docker compose up -d                    # gateway + node-1 + node-2 (healthchecked)
docker compose --profile broker up -d   # also boot the nats broker (nats://nats:4222)
curl -s http://127.0.0.1:8095/healthz   # {"ok":true,"service":"depot"}
curl -s http://127.0.0.1:8096/node/stats
docker compose down -v                  # stop and drop the named volumes
```

Every value a `hale habitat graft` / `hale habitat handover` supplies is honoured, each with a standalone
default so `docker compose config -q` stays green with nothing set:

| Compose variable | Default | Effect |
|---|---|---|
| `DEPOT_IMAGE` | `depot` | Image repository (`${DEPOT_IMAGE:-depot}:${HALE_DNA_REVISION:-dev}`) |
| `HALE_DNA_REVISION` | `dev` | Image tag / grafted revision |
| `HALE_DNA_BROKER_URL` | `nats://nats:4222` | `--nats` URL for the gateway, `node-1` and `node-2` |
| `HALE_VAULT_DIR` | `./deploy/no-vault` on the host, `/run/depot/no-vault` in the container | Vault root mounted read-only into the gateway (`deploy/no-vault/.gitkeep` keeps the empty directory in git). Set an **absolute** host path when overriding |
| `HALE_SECRET_OPERATOR_TOKEN` | empty | Vault slot name (`$HALE_VAULT_DIR/<slot>`) the gateway's `std::secret::Credential` resolves |
| `HALE_DNA_HOST_LISTEN` | `127.0.0.1` | Address every published port binds to (`:8095`, `:8096`, `:8097`, broker `:4222`) |
| `HALE_DNA_HOST_NAME` | `127.0.0.1` | Host name nodes advertise in `--public-url` (`http://${HALE_DNA_HOST_NAME:-127.0.0.1}:8096` / `:8097`) |
| `DEPOT_GATEWAY_PORT` / `DEPOT_NODE_1_PORT` / `DEPOT_NODE_2_PORT` | `8095` / `8096` / `8097` | Published host ports |
| `DEPOT_OPERATOR_TOKEN` / `DEPOT_TICKET_SECRET` | empty | Env sources for the sealed secrets (dev posture when unset) |

The image is a multi-stage `Dockerfile` (ubuntu:24.04 builder installs the released Hale `v0.53.0`, runs
`hale fetch` + `hale build ./apps/gateway` / `./apps/node`; a slim non-root runtime copies both binaries, the
checked-in `ui/`, and creates the storage roots). `docker build -t depot:dev .` builds it.

### Run the Live End-to-End Smoke Suite (2 Live Nodes + DNA Gates)

```sh
sh smoke_e2e.sh
```

`smoke_e2e.sh` boots an ephemeral Docker NATS broker (or uses `DEPOT_NATS_URL` when already set), then the
gateway on `:8095` and **two** live storage nodes — `node-1` on `:8096` (local ready, mount **unmounted**,
capacity `1KiB`) and `node-2` on `:8097` (local ready, mount **mounted**, capacity `1MiB`) — and exercises:

- **Core control/data plane:** health & stats on `:8095`, `:8096`, `:8097`, bucket CRUD, `POST /api/uploads` -> direct
  raw `PUT` to the winning node's `upload_url` -> catalog lists the object, upload replay (`410`), tampered
  sig/params (`403`), wrong size/sha256 (`400`), pre-upload quota rejection (`422`), duplicate
  `idempotency_key` (`409`), `GET /api/objects/{bucket}/{key}` -> direct `GET` on `download_url` -> exact bytes
  + `ETag`, download replay (`410`), Mount round-trip then removing `.depot-mounted` -> `503 BackendDown`
  without corrupting the catalog, `DELETE` (`204`) -> async blob removal on `$LOCAL_ROOT` with `/node/stats`
  `delete_events >= 1`, and a gateway restart reloading the catalog and minting fresh working download URLs.
- **Placement auctions:** a `mount` bucket routes automatically to `node-2` (the only node with a live
  mount); a `local` bucket routes to `node-2` on headroom (`1MiB > 1KiB`) while `node-1` releases its tentative
  hold (`active_reservations == 0`, `reserved_bytes == 0`) and `node-2` records `auctions_won >= 1`, with the
  download URL pointing directly at `:8097`; minting an upload ticket without uploading holds `reserved_bytes`
  / `active_reservations` on the winning node until the commit, then drops back to `0`; and stopping `node-2`
  fails over cleanly to `node-1` (`:8096`). `/api/stats` reports `auctions_run`.
- **Admin plane, metrics & static UI:** the gateway is booted with `DEPOT_OPERATOR_TOKEN` and `DEPOT_UI_DIR`, and
  the suite asserts the declarative `requires: [admin]` gate on `/admin/v1/status`, `/admin/v1/nodes` and
  `/admin/v1/activity` — `403` for an anonymous caller (the `public` principal holds no `admin` role), `401` for
  a wrong bearer (`OperatorBearer` rejects it), then `200` with the operator bearer — `AdminStatusResp`
  (`auth_required: true`, `ui_enabled: true`, accurate counters, `known_nodes`, `routing_rules`), `AdminNodesResp`
  (listing `node-1` with `last_seen`) and `AdminActivityResp` (the bounded ring); unauthenticated `GET /metrics`
  returns Prometheus `text/plain` carrying `depot_buckets`, `depot_objects`, `depot_total_bytes`,
  `depot_tickets_minted`, `depot_commits_recorded`, `depot_auctions_run`, `depot_known_nodes` and
  `depot_routing_rules`; and the single-origin static SPA UI
  serves `GET /` and the SPA route `/buckets/view` as `text/html` (`Cache-Control: no-cache`),
  `/assets/app.js` and `/assets/font.woff2` with `Cache-Control: public, max-age=31536000, immutable` (the
  `.woff2` byte-exact, embedded NULs surviving), `404` for a missing asset, and rejects `/../etc/passwd` path
  traversal with `400`.
- **Live admin plane (§11e):** the suite connects a real RFC 6455 WebSocket client to `/admin/v1/ws` — a
  missing or wrong token is refused with `kind: "unauthenticated"`, the operator `?access_token=` subscribes to
  `AdminActivity`, and a live bucket create + object put on `:8095` pushes `bucket_created`
  and `put` event frames over the open socket; the node answers `OPTIONS /u/test` with `204` +
  `Access-Control-Allow-Origin: *` and `Access-Control-Allow-Methods`; and a gateway booted with
  `DEPOT_UI_DIR=./ui` serves the checked-in console (`/`, `/buckets`, `/routes`, `/styles.css`, `/app.js` ->
  `200` with the expected content types, carbon Hale UI Kit tokens, the `/admin/v1/ws` client, one
  `<script src>` and zero inline handlers). There is **no** `/admin/v1/events` SSE endpoint any more: the
  mounted hub is the one live feed.
- **Operational & Habitat polish (§11f):** `--help` / `-h` on both binaries exits 0 and documents every flag; the
  gateway help lists no `--operator-token` (the bearer comes only from the sealed env/vault credential); a
  gateway and a node booted strictly through CLI flags on scratch ports (`--nats ""`, conflicting `DEPOT_*` env
  vars to prove flag precedence) print one non-secret startup line, answer `/healthz` and `/node/stats` with the
  CLI-named node identity and capacity, and exit 0 within 5s of `SIGTERM` with `shutdown complete` logged; plus
  `sh -n apps/node/install.sh`, the `install --plan` dry-run (exit 0, no host mutation) and
  `docker compose -f docker-compose.yml config -q`.
- **Admin-configured payload routing:** the suite drives the six `/admin/v1/routes*` rows through the
  declarative `requires: [admin]` gate (`403` anonymous, `401` bad bearer, `200`/`201`/`204` operator bearer),
  the CRUD lifecycle (create, list sorted by priority, get, patch, `409` duplicate, `422` invalid
  `min_size > max_size`, delete), the `POST /admin/v1/routes/explain` dry run (predicate matching, priority
  tie-break, disabled rule skipped, bucket fallback), and the live cutover: with the bucket defaulting to
  `local`, object A lands on `local`; an admin rule routing `payload_kind: "backup"` to `mount` (and a second
  rule pinning a `preferred_node`) then routes object B — uploaded with no backend named — to `mount` with
  `matched_rule_id` and a `routed_by` / `payload_kind`-stamped `ObjectMeta`; multipart honors the same rule;
  and **both** object A (on `local`) and object B (on `mount`) download with exact SHA-256 and bytes after the
  rule changed. The live WS `AdminActivity` publishes `route_created` / `route_patched` / `route_deleted` and
  `/metrics` exposes `depot_routing_rules`.
- **DNA standard gates:** `smoke_e2e.sh` also checks the committed `spec/` bundle never drifts
  (`hale api export --surface DepotApi --check spec ./apps/gateway`), asserts zero bare `@unbounded` across
  `apps/`, `lib/`, `proto/`, `policy/` and `fleet/`, and boots a live Habitat local-vault gateway
  (`DEPOT_OPERATOR_TOKEN` unset, a temp `HALE_VAULT_DIR` and `HALE_SECRET_OPERATOR_TOKEN=operator-token`) that
  answers `403` without a bearer and `200` `auth_required: true` with the vault bearer. Total: **passed, 0 failed**.

### HTTP API Surface

**Control-plane gateway (`127.0.0.1:8095`)** — metadata, quotas, ticket minting; never touches blobs:

**`DepotFallback` serves only the three non-RPC edge routes below** (`/healthz`, `/metrics` and the `StaticUi`
SPA) — it names **zero** auth or secret handles, because the `http::Rest` exposure owns `principals:`,
`roles:` and `anonymous:` and the `DepotApi` rows own `requires:`. Every `/admin/v1/*` path is answered by a
declarative `DepotApi` row, never by the fallback.

| Method & Path | Surface | Notes |
|---|---|---|
| `GET /healthz` | `DepotFallback` | `200` `{"ok":true,"service":"depot"}` — always open |
| `GET /metrics` | `DepotFallback` + `DepotMetrics` | `200` `text/plain; version=0.0.4; charset=utf-8` Prometheus exposition: `depot_buckets`, `depot_objects`, `depot_total_bytes`, `depot_tickets_minted`, `depot_commits_recorded`, `depot_auctions_run`, `depot_known_nodes` (unauthenticated, for scrapers) |
| `GET /admin/v1/status` | `DepotApi` row `requires: [admin]` | `AdminStatusResp`: the counters plus `auth_required`, `ui_enabled`, `known_nodes`. Refused anonymously (`403`, the `public` principal holds no `admin` role) and refused to a wrong bearer (`401`, `OperatorBearer` rejects it) when a token is configured; dev-open when no token is configured |
| `GET /admin/v1/nodes` | `DepotApi` row `requires: [admin]` | `AdminNodesResp`: every known storage node (`node_id`, `transfer_url`, `last_seen`) + `total` |
| `GET /admin/v1/activity` | `DepotApi` row `requires: [admin]` | `AdminActivityResp`: the bounded recent-activity ring (`entries` + lifetime `total`) |
| `GET /admin/v1/routes` | `DepotApi` row `requires: [admin]` | `RoutingRuleList`: every declared rule ascending by `priority`, then rule id, plus `total` (`403` anonymous, `401` bad bearer, `200` operator bearer) |
| `POST /admin/v1/routes` | `DepotApi` row `requires: [admin]` | `201` -> `RoutingRule` (stamps `created_at` / `updated_at`, journals `route_created`); `409` duplicate id or a 65th rule, `422` invalid rule id / `payload_kind` / `min_size > max_size` / unknown backend |
| `GET /admin/v1/routes/{id}` | `DepotApi` row `requires: [admin]` | `RoutingRule` (`404` unknown id) |
| `PATCH /admin/v1/routes/{id}` | `DepotApi` row `requires: [admin]` | `RoutingRule` — every field is optional (`x?: T`), so an explicit empty string clears a predicate and `max_size: 0` removes the upper bound; journals `route_patched` |
| `DELETE /admin/v1/routes/{id}` | `DepotApi` row `requires: [admin]` | `204` (`404` unknown id); journals `route_deleted` |
| `POST /admin/v1/routes/explain` | `DepotApi` row `requires: [admin]` | `RouteDecision` dry run for one would-be upload (`bucket`, `key`, `size`, `content_type`, `payload_kind`): `matched`, `rule_id`, `rule_name`, `priority`, target `backend` / `storage_class` / `preferred_node`, `reason` — no ticket minted |
| `ws /admin/v1/ws?access_token=…` | mounted `ws::Hub` (`requires: [admin]` on `proto::AdminActivity`) | The one live admin feed: `ws::Hub` mounted on the `http::Rest` exposure via `hubs:`, `bound: 64`, `on_full: drop_old`. A client sends `{"type":"subscribe","topic":"AdminActivity"}`; a missing/wrong token is refused with `{"type":"refusal","refusal":{"kind":"unauthenticated",…}}` and a principal without `admin` with a `forbidden` refusal. Server pushes `{"type":"event","topic":…,"seq":N,"payload":<ActivityEntry>}` per recorded mutation |
| `GET /`, `/buckets/*`, `/styles.css`, `/app.js`, `/assets/*` | `DepotFallback` + `StaticUi` | Single-origin static UI when `DEPOT_UI_DIR` is set (e.g. `DEPOT_UI_DIR=./ui` for the checked-in console): `/` and non-API/non-admin extension-less paths fall back to `index.html` (`Cache-Control: no-cache`), `/assets/*` is served `public, max-age=31536000, immutable`, binary-safe via `takeover_raw` + `send_fd` (`400` on path traversal, `404` on a missing asset or an unset `DEPOT_UI_DIR`) |
| `GET /api/stats` | `StorageRouter` | Catalog counts + `default_node_id`, `default_node_url`, `tickets_minted`, `commits_recorded`, `auctions_run` |
| `GET /api/buckets` | `StorageRouter` | List all configured buckets |
| `POST /api/buckets` | `StorageRouter` | Create bucket (`201`; `backend`: `local \| mount \| object`, `storage_class`: `hot \| warm \| cold`) |
| `GET /api/buckets/{name}` | `StorageRouter` | Fetch bucket config & usage |
| `PATCH /api/buckets/{name}` | `StorageRouter` | Partial update (`storage_class?`, `backend?`, `max_bytes?`) |
| `DELETE /api/buckets/{name}` | `StorageRouter` | Delete empty bucket (`204`; `409` if non-empty) |
| `GET /api/buckets/{name}/objects` | `StorageRouter` | List object metadata in bucket |
| `POST /api/uploads` | `StorageRouter` | Run a placement auction, then mint a one-time presigned upload URL targeting the winning node (`201`; quota gate before mint, `409` duplicate idempotency key, `503` when no node bids) |
| `POST /api/commits` | `StorageRouter` | Record a node's signed commit receipt (`200` -> `ObjectMeta`, resolving `node_url` from `NodeDirectory`) |
| `GET /api/objects/{bucket}/{key}` | `StorageRouter` | Mint a one-time presigned download URL aimed at the exact node holding the blob (`200` -> `DownloadTicketResp`) |
| `DELETE /api/objects/{bucket}/{key}` | `StorageRouter` | Delete object metadata (`204`; node purges the blob asynchronously) |

> The former `/admin/v1/events` SSE stream is **removed**: `ws::Hub` at `/admin/v1/ws` is the single live feed,
> and the snapshot + routing rows answer the rest. `hale api export --surface DepotApi --out spec ./apps/gateway`
> emits every admin row — the three snapshots and the six `/admin/v1/routes*` rows — with their
> `requires: [admin]` + role `admin` declarations into the committed `spec/` bundle.

#### Admin-configured payload routing (`routing-v1`)

An operator declares a `RoutingRule` that decouples a client's *semantic* `payload_kind` from the storage plane
that is currently active: the rule's predicates (`bucket`, `key_prefix`, `content_type_prefix`, `payload_kind`,
`min_size`..`max_size`; an empty predicate matches anything) decide the match, and the rule's target
(`backend`, `storage_class`, optional `preferred_node`) decides the plane. Rules resolve deterministically —
lowest `priority` number wins (1 = most preferred), ties break on the lexicographically smallest rule id, and
`enabled: false` keeps a rule for audit but never matches; with no match the bucket's own default applies
(`matched: false`, `reason: "bucket default"`). A client upload names only `payload_kind`; it never names a
backend, so cutting a payload kind to another plane is a rule change, not a client change.

```sh
# create a rule (requires: [admin]; duplicate id -> 409, min_size > max_size -> 422)
curl -s -X POST http://127.0.0.1:8095/admin/v1/routes \
  -H "Authorization: Bearer $OP" -H 'Content-Type: application/json' \
  -d '{"id":"backup-to-mount","name":"backups -> mount","priority":1,"payload_kind":"backup",
       "backend":"mount","storage_class":"hot","preferred_node":"node-2"}'

# dry-run: which rule wins for one would-be upload (mints no ticket, moves no bytes)
curl -s -X POST http://127.0.0.1:8095/admin/v1/routes/explain \
  -H "Authorization: Bearer $OP" -H 'Content-Type: application/json' \
  -d '{"bucket":"media","key":"backups/daily.tar","size":1500,"payload_kind":"backup"}'

# the console draws the same surface at /routes (rule table, new-rule form, Explain dry-run)
```

The committed `ObjectMeta` records the routing provenance (`payload_kind`, `routed_by`) alongside the `backend`
and `node_url` it actually landed on, so objects committed before a rule change keep downloading from their
original plane. The full walkthrough — CRUD, `explain`, priority tie-break, disabled rules, live cutover,
`preferred_node` pinning, multipart, WS `route_created`/`route_patched`/`route_deleted` and
`depot_routing_rules` — is the routing section of `smoke_e2e.sh`.

**Storage node (default `127.0.0.1:8096`)** — owns the drivers, the blob bytes and its reservation holds:

| Method & Path | Notes |
|---|---|
| `OPTIONS *` | CORS preflight: `204 No Content` with `Access-Control-Allow-Origin: *`, `Access-Control-Allow-Methods`, `Access-Control-Allow-Headers`, `Access-Control-Expose-Headers` — so a browser page served by the gateway can PUT/GET straight at the node |
| `GET /healthz` | `200` `{"ok":true,"service":"depot-node","node_id":"..."}` |
| `GET /node/stats` | `200` JSON `NodeStats` (driver health, event counters, `used_tickets`, upload/download counts, plus `capacity_bytes`, `used_bytes`, `reserved_bytes`, `active_reservations`, `bids_sent`, `auctions_won`) |
| `PUT /u/:ticket_id` | Redeem a one-time upload ticket (`403` bad sig, `410` expired/spent, `400` size/sha256 mismatch, `503` backend down, `200` committed `ObjectMeta`) |
| `GET /d/:ticket_id` | Redeem a one-time download ticket (`403` bad sig, `410` expired/spent, `404` missing, `503` backend down, `500` sha mismatch, `200` raw bytes + `ETag: "<sha256>"`) |

### Binary Backend API (`lib/backends/`)

Every driver exposes both a string API and a **binary-safe** pair for the node's transfer routes:

| Driver | String | Binary (`Bytes`) |
|---|---|---|
| `LocalBackend` | `put(bucket, key, data) -> sha256`, `get(bucket, key) -> String` | `put_bytes(bucket, key, data) -> sha256`, `get_bytes(bucket, key) -> Bytes` |
| `MountBackend` | `put`, `get` | `put_bytes`, `get_bytes` (same `.staging/` + `rename` discipline) |
| `ObjectBackend` | `put`, `get` | `put_bytes`, `get_bytes` (SigV4 over raw bytes) |

All three also keep `head_size(bucket, key) -> ByteCount`, `remove(bucket, key)`, and `kind()`.

---

## 4. Roadmap to `1.0`

`depot` ships the pre-`1.0` vertical slice (control plane, multi-node storage over NATS with placement auctions,
admin API + Prometheus `/metrics`, and Habitat `[dna]` seam). The three pre-`1.0` milestones in
[`DIRECTION.md`](./DIRECTION.md) are all **DONE**:

1. **Node transfer completeness — DONE:** `HEAD`, `Range` / `206` / `416`, `If-None-Match` / `304`, and multipart
   upload sessions (`POST /api/multipart`, presigned part PUTs, complete/abort) with richer node health.
2. **Live admin plane & browser console — DONE:** the declarative `requires: [admin]` rows at
   `/admin/v1/{status,nodes,activity}` (enforced by `admin::OperatorBearer` + `admin::AdminRoles` named on the
   `http::Rest` exposure), the mounted `ws::Hub` feed at `/admin/v1/ws` (`requires: [admin]` on
   `proto::AdminActivity`), the activity ring, node CORS, and the checked-in Hale UI kit console served straight
   from `DEPOT_UI_DIR`.
3. **Operational & Habitat polish — DONE:** CLI flags that beat `DEPOT_*` env vars, non-secret startup logging,
   graceful `SIGTERM` shutdown, `docker-compose.yml` + `Dockerfile`, and the `[dna.host.node]` Habitat per-host
   node declaration backed by `apps/node/install.sh`.

**Admin-configured payload routing (`routing-v1`) — DONE:** typed `RoutingRule` CRUD plus the `explain`
dry-run on six declarative `requires: [admin]` `DepotApi` rows (`/admin/v1/routes*`), a semantic
`payload_kind` that decouples clients from whichever storage plane is active (live upload and multipart
cutover with `preferred_node` pinning), the CSP-safe `/routes` console view (rule table, new-rule form,
Explain dry run) and the root docs that describe it. Older objects keep downloading from the plane they were
committed to; the rule set only decides where *new* uploads go.

Post-`1.0` (explicitly out of scope for `1.0`): active multi-replica tiering/bit-rot scrubbing, multi-gateway HA
catalog clustering (Postgres/JetStream), and multi-DC sync.

---

## 5. `depot` as an Agentic Training & Evaluation Ground

Because Hale is out-of-distribution for frontier and local models alike, simple CRUD toy benchmarks saturate too
early. `depot` was specifically engineered as a **multi-seed, multi-binary, compiler-verified evaluation ground**
that stresses every hard dimension of autonomous software engineering at once:

- **Architectural decomposition & seam discipline** across 12 seeds (`SPEC.md` -> `SEAMS.md` -> parallel workers
  -> integration -> E2E QA).
- **Compile-time law proving** (`hale verify` `0 findings`, `adopt`, `forbid reaches ... avoiding`,
  `effects(secret_use)`, `placement` sync/async I/O separation, `hale fleet check`).
- **Real systems engineering edge cases** (atomic same-mount staging, mount-sentinel liveness, AWS SigV4
  byte/HMAC crypto under secret taint analysis, one-time HMAC ticket replay protection, scatter-gather placement
  auctions over a vendored NATS client, short-lived reservation holds with expiry pruning, bus-delivery
  scheduling on a cooperative pool and `pinned` loci).

### Using `depot` to Benchmark New Models, Hats, or Harnesses

`depot` supports three repeatable benchmark tiers against the same objective oracle (`hale test` + `hale verify`
`0 findings` + `hale fleet check` + `smoke_e2e.sh`):

1. **Single-seed slice (10–25 min):** Keep `proto/` and `SEAMS.md` fixed; wipe `lib/catalog/` (stateful `@form` +
   `closure` + persistence) or `lib/backends/` (FS + Mount + SigV4 crypto + secrets) and benchmark a single model/prompt.
2. **Integration & law-proving slice (10–15 min):** Keep Layers 0–1 fixed; wipe `lib/placement/`, `lib/router/`,
   `lib/nodestore/`, `apps/gateway/`, `apps/node/`, and `fleet/` and measure how cleanly a model composes `main locus`,
   `claims`, `placement`, and `fleet locus`.
3. **Full clean-room team run (4 stages):** Start from [`SPEC.md`](./SPEC.md) alone in a fresh worktree and score
   wall time, total rounds, compile errors, `Toolchain::doc` lookups, seam defects, `hale verify` findings, and
   `smoke_e2e.sh` pass rate.
