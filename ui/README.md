# Depot operator console (`ui/`)

A zero-build, CSP-safe operator console for the Depot admin plane. Served by the
gateway's `admin::StaticUi` single-origin fallback — no bundler, no framework,
no npm install; the browser loads `index.html`, `/styles.css` and `/app.js`
straight off disk. `StaticUi` is the only thing `DepotFallback` serves besides
`/healthz` and `/metrics`: the edge fallback holds **zero** auth or secret
handles, so every admin path is answered by the declarative surface, never by
the console's front.

## What it talks to

| Surface | Use |
|---|---|
| `GET /admin/v1/status` | Overview KPIs (`buckets`, `objects`, `total_bytes`, `tickets_minted`, `commits_recorded`, `known_nodes`, `routing_rules`), auth-mode auto-detect (`auth_required`) |
| `GET /admin/v1/nodes` | Nodes view roster; the per-node `/node/stats` probe is a direct browser call to each node's `transfer_url` |
| `GET /admin/v1/activity` | Activity view initial ring (replay) |
| `GET /admin/v1/routes` | Routing view: every declared rule (ascending priority, then id) |
| `GET /admin/v1/routes/{id}` | Routing view: fetch one rule |
| `POST /admin/v1/routes` | Routing view: create a rule (`201`; `409` duplicate id, `422` invalid predicate/size or backend) |
| `PATCH /admin/v1/routes/{id}` | Routing view: toggle `enabled`, edit a rule inline, or clear a predicate with an explicit empty string |
| `DELETE /admin/v1/routes/{id}` | Routing view: delete a rule (`204`) |
| `POST /admin/v1/routes/explain` | Routing view: Explain dry-run — resolve one would-be upload against the live rule set without minting a ticket |
| `ws /admin/v1/ws?access_token=…` | Live feed: the mounted `ws::Hub`; the client sends `{"type":"subscribe","topic":"AdminActivity"}` |
| `POST/GET/PATCH/DELETE /api/*` | Bucket and object control plane (no declared `requires:` — reached under the anonymous `public` principal) |
| direct-to-node `PUT upload_url` / `GET download_url` | Browser uploads and downloads go straight to the storage node (the node answers CORS preflight with `204` + allow headers), so the gateway never carries blob bytes |

### Auth model

`/admin/v1/status`, `/admin/v1/nodes`, `/admin/v1/activity` and all six
`/admin/v1/routes*` rows (`GET /admin/v1/routes`, `POST /admin/v1/routes`,
`GET /admin/v1/routes/{id}`, `PATCH /admin/v1/routes/{id}`,
`DELETE /admin/v1/routes/{id}`, `POST /admin/v1/routes/explain`) are declarative
`DepotApi` rows carrying `requires: [admin]`; the mounted `ws::Hub` names the
same role on its `AdminActivity` binding. There are exactly two enforcers, both
named on the surface and both in `lib/admin/`:

| Piece | Where it is named |
|---|---|
| `admin::OperatorBearer` (`std::api::BearerSource`) | `principals:` on the gateway's `http::Rest` and on the mounted `ws::Hub` |
| `admin::AdminRoles` (`std::api::RoleSource`, role `admin`) | `roles:` on the same `http::Rest` and `ws::Hub` |

The console keeps the operator token in `sessionStorage` and sends it only on
`/admin/v1/*` and on the ws URL. It attaches `Authorization` nowhere else: the
`/api/*` rows declare no `requires:` and the console does not send the bearer
there.

The refusal policy is the compiler's, not this file's: a caller with no bearer
is refused `403` (the anonymous `public` principal does not hold the `admin`
role — when the gateway runs with a token configured) and a wrong or stale
bearer is refused `401` (`OperatorBearer` rejects it). `api()` treats **both**
statuses the same way — it clears the stored token, re-renders the auth badge
and re-opens the operator bearer prompt — and the ws client does the same on an
`unauthenticated` or `forbidden` refusal frame.

When the gateway runs with no operator token configured the roles source is
dev-open: an anonymous caller is admitted under the `public` principal and
`/admin/v1/status` answers `200` with `auth_required: false` — the console
auto-detects standalone dev mode and skips the prompt.

### Upload path (browser → node)

1. Read the picked file into an `ArrayBuffer`.
2. `crypto.subtle.digest('SHA-256', …)` in the browser.
3. `POST /api/uploads` for a one-time presigned `upload_url`. The optional
   **payload kind** field is the client's *semantic* label for the bytes
   (`backup`, `media`, `log`, …); it is sent as `payload_kind` only when
   non-empty and never names a backend or a storage class.
4. `PUT` the bytes straight at the node's `upload_url`. The upload toast reports
   the routed backend and the matched rule id (`uploaded <key> → mount via rule
   backup-to-mount`) when a rule matched.

### Routing view (`/routes`)

The Routing tab is the operator face of **admin-configured payload routing** —
the console draws the live rule set and lets an operator change it without a
redeploy or a client change:

- **Active routing rules:** the `GET /admin/v1/routes` table — priority, rule id
  and name, a compact predicate summary (`bucket=… · key=…* · ct=…* ·
  kind=… · 1.0 KiB..2.0 MiB`, or `any` for an unconstrained rule), the target
  plane (`backend / storage_class`, plus `@ preferred_node` when the rule pins a
  node), an `enabled` / `disabled` badge, and per-row buttons for **toggle**
  (`PATCH /admin/v1/routes/{id}` with `{id, enabled}`), **edit** (an inline
  PATCH row prefilled with the rule's values — emptying a predicate field clears
  it) and **delete** (`DELETE /admin/v1/routes/{id}`).
- **New routing rule:** `POST /admin/v1/routes` with `id`, `name`, `priority`
  (1..10), the optional predicates (`bucket`, `key_prefix`,
  `content_type_prefix`, `payload_kind`, `min_size`, `max_size` in bytes), the
  target `backend` (`local` / `mount` / `object`), `storage_class`
  (`hot` / `warm` / `cold`), an optional `preferred_node`, and `enabled`.
- **Explain route (dry-run):** `POST /admin/v1/routes/explain` with bucket, key,
  size, content type and payload kind, drawing the decision: whether a rule
  matched or the bucket default applies, the winning `rule_id` / `rule_name` /
  `priority`, the target `backend` / `storage_class` / `preferred_node`, and the
  gateway's `reason`. Nothing is minted and no bytes move — a dry run.

### `payload_kind` semantics

`payload_kind` is deliberately **decoupled from storage**: it says *what the
payload is*, never *where it lives*. A rule's predicates decide the match
(`bucket` exact, `key_prefix` / `content_type_prefix` prefix, `payload_kind`
exact, `min_size..max_size` bounds — an empty predicate matches anything), and
the rule's target decides the plane. Rules resolve deterministically: the lowest
`priority` number wins (1 = most preferred) and ties break on the
lexicographically smallest rule id, so every caller that saw the same live rule
set reaches the same decision. A disabled rule stays in the table for audit but
never matches. With no matching rule the upload takes the bucket's configured
default (`reason: "bucket default"`).

Switching which plane a payload kind lands on is therefore a rule change, not a
client change: uploads committed under the old rule keep their own
`backend` / `node_url` in the catalog and continue to download from the node
that holds them. The Objects table shows the `backend`, `routed by` and
`payload kind` each object was committed with, and the Activity view's kind
filter carries the `route_created` / `route_patched` / `route_deleted` control
events.

### Themes

The stylesheet is the Hale UI Kit's seven-theme token set (carbon, paper,
contrast, contrast-light, blueprint, vfd, ledger) copied verbatim at the top of
`ui/styles.css`; every console rule below uses only `var(--color-*)` /
`var(--*)` custom properties, so swapping `data-theme` on `<html>` restyles the
whole instrument. The selector persists the choice in `localStorage` under
`depot.ui.theme` (`auto` follows the system colour scheme).

## Running it standalone

```sh
DEPOT_TICKET_SECRET=dev-secret-0123456789 \
DEPOT_CATALOG_FILE=/tmp/depot-catalog.json \
DEPOT_OPERATOR_TOKEN=operator-token \
DEPOT_UI_DIR=./ui \
  ./apps/gateway/gateway
```

Then open <http://127.0.0.1:8095/>. `DEPOT_UI_DIR=./ui` is what enables the
edge fallback's static SPA (`ui_enabled: true` on `/admin/v1/status`); with it
unset or empty every non-RPC path `404`s. Drop `DEPOT_OPERATOR_TOKEN` to run the
admin plane dev-open (anonymous `public` holds `admin`); with it set, the three
admin rows answer `403` anonymously and `401` to a wrong bearer.

Useful environment keys, all read by the gateway's `fn main()`:

| Variable | Meaning |
|---|---|
| `DEPOT_UI_DIR` | Directory the static fallback serves (`./ui` for this console) |
| `DEPOT_OPERATOR_TOKEN` | Operator bearer token; unset/empty = open dev mode |
| `DEPOT_CATALOG_FILE` | Catalog snapshot path |
| `DEPOT_NATS_URL` | NATS broker URL for placement |
| `DEPOT_NODE_ID` / `DEPOT_NODE_URL` | Default storage node identity/URL |

Storage nodes must be running for uploads to complete: the gateway mints
tickets, the node redeems them.

## Habitat `[dna.ui.admin]`

The repository's `hale.toml` already declares the admin face:

```toml
[dna.ui.admin]
label = "depot admin"
service = "gateway"
path = "/"
login = "operator-token"
```

`service = "gateway"` names the binary whose admin plane the console fronts,
`path = "/"` is where `index.html` is served, and `login = "operator-token"`
names the drawn secret (`[dna.secrets.operator-token]`) that gates it. Under a
Habitat run the console is reached through the habitat face at that path rather
than by pointing a browser at the loopback port directly; `DEPOT_UI_DIR=./ui`
is still what supplies the assets.

## CSP posture

`ui/index.html` carries **zero inline `<script>` tags** and **zero inline event
handler attributes**; `ui/app.js` is a module that builds every node with
`createElement` + `textContent` and never assigns `innerHTML`, so a bucket name
or object key containing markup renders as text. The page therefore loads under
a strict `script-src 'self'` policy with no `'unsafe-inline'`.

## Files

| File | Role |
|---|---|
| `index.html` | Shell: left rail, canvas, evidence bar, auth modal — external assets only |
| `styles.css` | Hale UI Kit token block (verbatim) + laboratory-instrument console rules |
| `app.js` | Vanilla ES module: auth, theme, ws live feed, five views (overview, buckets & objects, routing, nodes, activity) |
| `README.md` | This file |

## Edge routes this console does NOT own

The gateway's `DepotFallback` serves only non-RPC edge routes — `GET /healthz`,
`GET /metrics` and the `StaticUi` SPA above — and declares no auth or secret
handles at all. The redundant `/admin/v1/events` SSE endpoint is **gone**: the
mounted `ws::Hub` at `/admin/v1/ws` is the one live feed, and the
`/admin/v1/{status,nodes,activity}` plus `/admin/v1/routes*` rows answer the
snapshots and the routing CRUD/explain surface.
