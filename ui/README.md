# Depot operator console (`ui/`)

A zero-build, CSP-safe operator console for the Depot admin plane. Served by the
gateway's `admin::StaticUi` single-origin fallback — no bundler, no framework,
no npm install; the browser loads `index.html`, `/styles.css` and `/app.js`
straight off disk.

## What it talks to

| Surface | Use |
|---|---|
| `GET /admin/v1/status` | Overview KPIs, auth-mode auto-detect (`auth_required`) |
| `GET /admin/v1/nodes` | Nodes view roster; the per-node `/node/stats` probe is a direct browser call to each node's `transfer_url` |
| `GET /admin/v1/activity` | Activity view initial ring (replay) |
| `GET /admin/v1/events` | SSE — `event: ready` (`AdminStatusResp`), then `event: activity` (`AdminActivityResp`) |
| `ws /admin/v1/ws?access_token=…` | Live feed: the mounted `ws::Hub`; the client sends `{"type":"subscribe","topic":"__lib_proto___proto__AdminActivity"}` |
| `POST/GET/PATCH/DELETE /api/*` | Bucket and object control plane (`std::api::NoBearer` — **no** bearer header) |
| direct-to-node `PUT upload_url` / `GET download_url` | Browser uploads and downloads go straight to the storage node (the node answers CORS preflight with `204` + allow headers), so the gateway never carries blob bytes |

### Auth model

The admin plane is fail-closed behind `admin::OperatorBearer`. The console keeps
the operator token in `sessionStorage` and sends it only on `/admin/v1/*` and on
the ws URL. `/api/*` is served through `std::api::NoBearer`, which **refuses** a
bearer header — so the console attaches `Authorization` only where the plane
wants it. On a `401` the token is cleared and the prompt re-opens.

When the gateway runs with no operator token configured, `/admin/v1/status`
answers `200` with `auth_required: false` — the console auto-detects standalone
dev mode and skips the prompt.

### Upload path (browser → node)

1. Read the picked file into an `ArrayBuffer`.
2. `crypto.subtle.digest('SHA-256', …)` in the browser.
3. `POST /api/uploads` for a one-time presigned `upload_url`.
4. `PUT` the bytes straight at the node's `upload_url`.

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
static fallback (`ui_enabled: true` on `/admin/v1/status`); with it unset or
empty every non-API path is a `404`.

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
| `app.js` | Vanilla ES module: auth, theme, ws live feed, four views |
| `README.md` | This file |
