#!/bin/sh
# smoke_e2e.sh — Depot v2.2 live E2E smoke test (control-plane gateway + TWO
# storage nodes over a real NATS broker).
#
# Boots an ephemeral NATS server (or uses DEPOT_NATS_URL), then the REAL
# binaries: the control-plane gateway (:8095) FIRST — no unix socket, no boot
# order — then two storage nodes that bid in the scatter-gather placement
# auction and hold short-lived reservations:
#   • node-1 (:8096): local ready, mount UNMOUNTED, capacity 1KiB
#   • node-2 (:8097): local ready, mount MOUNTED (.depot-mounted), capacity 1MiB
#
# Asserts the v2 contract (bucket CRUD, presigned PUT/GET, replay 410, tamper
# 403, size/sha mismatch 400, quota 422, idempotency 409, mount unmounted 503
# with catalog intact, DELETE async purge over NATS, gateway restart reload)
# PLUS the v2.1 auction contract:
#   • mount bucket routes to node-2 (the only node with a live mount)
#   • local bucket routes to node-2 (1MiB headroom > 1KiB), node-1 releases
#     its tentative hold (active_reservations=0, reserved_bytes=0), node-2
#     records auctions_won >= 1, download URL points at :8097
#   • minting a ticket holds reserved_bytes / active_reservations until the
#     upload commits, then drops back to 0
#   • stopping node-2 fails over cleanly to node-1 (:8096) for a small upload
#
# PLUS the v2.2 admin-plane contract:
#   • declarative admin plane: /admin/v1/status, /admin/v1/nodes and
#     /admin/v1/activity are DepotApi rows carrying `requires: [admin]`,
#     enforced by the exposure's `principals:` (OperatorBearer) and `roles:`
#     (AdminRoles) — so an anonymous caller is refused 403 (the `public`
#     principal holds no `admin` role), a wrong bearer is 401, and the operator
#     bearer is 200. No handler hand-rolls the gate.
#   • unauthenticated Prometheus /metrics (depot_buckets, depot_objects,
#     depot_auctions_run, depot_known_nodes)
#   • single-origin static SPA UI (index.html shell, /assets/* immutable
#     caching, exact binary .woff2 bytes incl. NUL, 404 on missing assets,
#     path traversal rejected)
#
# PLUS the v2.3 multipart upload session contract (DIRECTION.md §1):
#   • POST /api/multipart opens a session on the winning node; part tickets
#     sign a presigned PUT /mp/<upload_id>/<part_number> URL, the complete
#     ticket signs POST /mp/<upload_id>/complete, the abort ticket signs
#     DELETE /mp/<upload_id>
#   • 3 binary parts carrying NUL bytes assemble into the exact object, which
#     the gateway catalog lists and GET downloads byte-exact
#   • a tampered part signature is 403, a wrong part sha256 400, a spent
#     ticket replay 410
#   • the node purges its staged parts on both complete and abort, and a
#     later complete is refused
#
# PLUS the v2.4 live admin plane contract (DIRECTION.md §2, section 11e):
#   • live ws::Hub at /admin/v1/ws: a missing/wrong token is refused with
#     kind "unauthenticated", the operator token subscribes to
#     AdminActivity, and a live bucket create + object
#     put on :8095 push event frames over the open socket
#   • the LIVE feed is that mounted ws::Hub only: the redundant
#     /admin/v1/events SSE endpoint is removed (404, no text/event-stream)
#   • the node answers an OPTIONS preflight with 204 + Access-Control-*
#     allow headers, so browser uploads/downloads go straight at the node
#   • the real console is served with DEPOT_UI_DIR=./ui (index, SPA route,
#     Hale UI Kit carbon tokens, /admin/v1/ws client, zero inline scripts)
#
# Usage: sh smoke_e2e.sh          (from the repo root; exits 0 = all green)

set -u

BIND="127.0.0.1:8095"
BASE="http://$BIND"
GW_BIN="./apps/gateway/gateway"
NODE_BIN="./apps/node/node"
SECRET="depot-smoke-ticket-secret-0123456789"
OP_TOKEN="depot-smoke-operator-token-012345"

# Two storage nodes bid in the placement auction:
#   node-1 (:8096) local ready, mount UNMOUNTED, capacity 1KiB
#   node-2 (:8097) local ready, mount MOUNTED,   capacity 1MiB
NODE1_ID="node-1"
NODE1_BIND="127.0.0.1:8096"
NODE1_BASE="http://$NODE1_BIND"
NODE2_ID="node-2"
NODE2_BIND="127.0.0.1:8097"
NODE2_BASE="http://$NODE2_BIND"

# NODE_ID / NODE_BASE / NODE_BIND name the node that WINS every upload in this
# run (node-2: 1MiB headroom beats node-1's 1KiB, and only node-2 is mounted).
NODE_ID="$NODE2_ID"
NODE_BIND="$NODE2_BIND"
NODE_BASE="$NODE2_BASE"
GW_NODE_ID="$NODE1_ID"
GW_NODE_URL="$NODE1_BASE"

NATS_CONTAINER="depot-e2e-nats-$$"
NATS_PORT=14222
if [ -z "${DEPOT_NATS_URL:-}" ]; then
  DEPOT_NATS_URL="nats://127.0.0.1:$NATS_PORT"
  START_NATS=1
else
  START_NATS=0
fi

PASS=0
FAIL=0
FAILED_NAMES=""

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES\n  - $1"; printf '  FAIL %s\n' "$1"; }

# check <name> <expected-substring> <actual>
check() {
  case "$3" in
    *"$2"*) ok "$1" ;;
    *) bad "$1 (wanted [$2], got [$3])" ;;
  esac
}

# http <method> <path> [json-body] -> sets CODE and BODY (gateway :8095)
http() {
  if [ $# -ge 3 ]; then
    BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$BASE$2" \
      -H 'content-type: application/json' -d "$3" 2>/dev/null)
  else
    BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$BASE$2" 2>/dev/null)
  fi
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# node_http <method> <path> -> sets CODE and BODY (the winning node, NODE_BASE)
node_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$NODE_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# node1_http <method> <path> / node2_http <method> <path> -> CODE, BODY
node1_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$NODE1_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}
node2_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$NODE2_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# json_num <json> <field> — the numeric value of a JSON number field
json_num() { printf '%s' "$1" | sed -n "s/.*\"$2\":\([0-9][0-9]*\).*/\1/p"; }

# put_raw <url> <raw-body> -> sets CODE and BODY (direct upload to the node)
put_raw() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X PUT --data-binary "$2" "$1" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# dl_get <url> -> sets CODE, TMP_BODY (exact bytes) and TMP_HDR (response headers)
dl_get() {
  CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' "$1" 2>/dev/null)
}

expect_code() { check "$1" "$2" "$CODE"; }

sha_of() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }

# url_field <json> <field> — the string value of a JSON string field
url_field() { printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p"; }

cleanup() {
  [ -n "${GW_PID:-}" ] && kill "$GW_PID" 2>/dev/null
  [ -n "${NODE1_PID:-}" ] && kill "$NODE1_PID" 2>/dev/null
  [ -n "${NODE2_PID:-}" ] && kill "$NODE2_PID" 2>/dev/null
  wait 2>/dev/null
  if [ "${START_NATS:-0}" = "1" ]; then
    docker rm -f "$NATS_CONTAINER" >/dev/null 2>&1
  fi
  [ -n "${LOCAL_ROOT1:-}" ] && rm -rf "$LOCAL_ROOT1"
  [ -n "${LOCAL_ROOT2:-}" ] && rm -rf "$LOCAL_ROOT2"
  [ -n "${MOUNT_DIR1:-}" ] && rm -rf "$MOUNT_DIR1"
  [ -n "${MOUNT_DIR2:-}" ] && rm -rf "$MOUNT_DIR2"
  [ -n "${CAT_FILE:-}" ] && rm -f "$CAT_FILE"
  [ -n "${GW_LOG:-}" ] && rm -f "$GW_LOG"
  [ -n "${NODE1_LOG:-}" ] && rm -f "$NODE1_LOG"
  [ -n "${NODE2_LOG:-}" ] && rm -f "$NODE2_LOG"
  [ -n "${TMP_BODY:-}" ] && rm -f "$TMP_BODY"
  [ -n "${TMP_HDR:-}" ] && rm -f "$TMP_HDR"
  [ -n "${EXPECT_FILE:-}" ] && rm -f "$EXPECT_FILE"
  [ -n "${BIN_FILE:-}" ] && rm -f "$BIN_FILE"
  [ -n "${MP1:-}" ] && rm -f "$MP1"
  [ -n "${MP2:-}" ] && rm -f "$MP2"
  [ -n "${MP3:-}" ] && rm -f "$MP3"
  [ -n "${MP3_WRONG:-}" ] && rm -f "$MP3_WRONG"
  [ -n "${MP_CAT:-}" ] && rm -f "$MP_CAT"
  [ -n "${UI_DIR:-}" ] && rm -rf "$UI_DIR"
  [ -n "${CLI_GW_PID:-}" ] && kill "$CLI_GW_PID" 2>/dev/null
  [ -n "${CLI_NODE_PID:-}" ] && kill "$CLI_NODE_PID" 2>/dev/null
  [ -n "${CLI_OUT:-}" ] && rm -f "$CLI_OUT"
  [ -n "${CLI_LOG_GW:-}" ] && rm -f "$CLI_LOG_GW"
  [ -n "${CLI_LOG_NODE:-}" ] && rm -f "$CLI_LOG_NODE"
  [ -n "${CLI_CAT:-}" ] && rm -f "$CLI_CAT"
  [ -n "${CLI_LOCAL:-}" ] && rm -rf "$CLI_LOCAL"
  [ -n "${CLI_MOUNT:-}" ] && rm -rf "$CLI_MOUNT"
  [ -n "${CLI_HOME:-}" ] && rm -rf "$CLI_HOME"
  [ -n "${CLI_PLAN:-}" ] && rm -f "$CLI_PLAN"
  [ -n "${VAULT_GW_PID:-}" ] && kill "$VAULT_GW_PID" 2>/dev/null
  [ -n "${VAULT_DIR:-}" ] && rm -rf "$VAULT_DIR"
  [ -n "${VAULT_LOG:-}" ] && rm -f "$VAULT_LOG"
  [ -n "${VAULT_CAT:-}" ] && rm -f "$VAULT_CAT"
  [ -n "${DNA_OUT:-}" ] && rm -f "$DNA_OUT"
}
trap cleanup EXIT INT TERM

# ── 0. Preflight ─────────────────────────────────────────────────────────────
printf 'Depot v2.2 live E2E smoke test (gateway + 2 nodes, NATS placement auction)\n'

for b in "$GW_BIN" "$NODE_BIN"; do
  if [ ! -x "$b" ]; then
    printf 'FATAL: %s missing — run `hale build ./apps/gateway` / `hale build ./apps/node` first\n' "$b"
    exit 2
  fi
done
for bp in "$BIND" "$NODE1_BIND" "$NODE2_BIND"; do
  if curl -s -m 1 -o /dev/null "http://$bp/healthz" 2>/dev/null; then
    printf 'FATAL: something is already listening on %s\n' "$bp"
    exit 2
  fi
done

# ── 0b. NATS broker (ephemeral Docker container unless DEPOT_NATS_URL given) ─
if [ "$START_NATS" = "1" ]; then
  docker rm -f "$NATS_CONTAINER" >/dev/null 2>&1
  docker run --rm -d --name "$NATS_CONTAINER" \
    -p "127.0.0.1:$NATS_PORT:4222" nats:2.11-alpine >/dev/null 2>&1
  # curl exits 7 while nothing is listening; any other code means the TCP port
  # accepted the connection (NATS is not HTTP, so a non-7 code is the signal).
  i=0
  NATS_UP=0
  while [ $i -lt 100 ]; do
    curl -s -m 1 -o /dev/null "http://127.0.0.1:$NATS_PORT/" >/dev/null 2>&1
    [ $? -ne 7 ] && { NATS_UP=1; break; }
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$NATS_UP" = "1" ]; then
    ok "NATS broker up at $DEPOT_NATS_URL (container $NATS_CONTAINER)"
  else
    bad "NATS broker did not come up on 127.0.0.1:$NATS_PORT"
    exit 1
  fi
else
  ok "using existing NATS broker at $DEPOT_NATS_URL"
fi

LOCAL_ROOT1=$(mktemp -d /tmp/depot-smoke-local1.XXXXXX)
LOCAL_ROOT2=$(mktemp -d /tmp/depot-smoke-local2.XXXXXX)
MOUNT_DIR1=$(mktemp -d /tmp/depot-smoke-mount1.XXXXXX)
MOUNT_DIR2=$(mktemp -d /tmp/depot-smoke-mount2.XXXXXX)
# node-2's mount is MOUNTED; node-1's mount is deliberately UNMOUNTED.
touch "$MOUNT_DIR2/.depot-mounted"
CAT_FILE=$(mktemp /tmp/depot-smoke-catalog.XXXXXX)
rm -f "$CAT_FILE"
GW_LOG=$(mktemp /tmp/depot-smoke-gw.XXXXXX)
NODE1_LOG=$(mktemp /tmp/depot-smoke-node1.XXXXXX)
NODE2_LOG=$(mktemp /tmp/depot-smoke-node2.XXXXXX)
TMP_BODY=$(mktemp /tmp/depot-smoke-body.XXXXXX)
TMP_HDR=$(mktemp /tmp/depot-smoke-hdr.XXXXXX)
EXPECT_FILE=$(mktemp /tmp/depot-smoke-expect.XXXXXX)

# v2.2 static SPA UI served from a single origin by the gateway. The .woff2
# fixture deliberately embeds NUL bytes so a text-mode read/rewrite would
# corrupt it — only byte-exact passthrough survives cmp.
UI_DIR=$(mktemp -d /tmp/depot-smoke-ui.XXXXXX)
mkdir -p "$UI_DIR/assets"
printf '%s\n' '<!doctype html><html><body>depot-ui-shell</body></html>' > "$UI_DIR/index.html"
printf '%s\n' 'console.log("depot-ui");' > "$UI_DIR/assets/app.js"
printf 'wOF2\000\001\000\000DEPOT\000BIN' > "$UI_DIR/assets/font.woff2"

# ── 1. Boot: GATEWAY FIRST (no unix socket, no boot-order coupling) ─────────
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_CATALOG_FILE="$CAT_FILE" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_ID="$GW_NODE_ID" \
  DEPOT_NODE_URL="$GW_NODE_URL" \
  DEPOT_OPERATOR_TOKEN="$OP_TOKEN" \
  DEPOT_UI_DIR="$UI_DIR" \
  "$GW_BIN" >"$GW_LOG" 2>&1 &
GW_PID=$!

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  ok "control-plane gateway serving on $BIND (booted BEFORE any node)"
else
  bad "gateway never became healthy on $BIND"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  exit 1
fi

# ── 1b. node-1 (:8096): local ready, mount UNMOUNTED, capacity 1KiB ─────────
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_ID="$NODE1_ID" \
  DEPOT_NODE_PORT=8096 \
  DEPOT_NODE_PUBLIC_URL="$NODE1_BASE" \
  DEPOT_NODE_CAPACITY_BYTES=1024 \
  DEPOT_GATEWAY_URL="$BASE" \
  DEPOT_LOCAL_ROOT="$LOCAL_ROOT1" \
  DEPOT_MOUNT_DIR="$MOUNT_DIR1" \
  "$NODE_BIN" >"$NODE1_LOG" 2>&1 &
NODE1_PID=$!

# ── 1c. node-2 (:8097): local ready, mount MOUNTED, capacity 1MiB ───────────
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_ID="$NODE2_ID" \
  DEPOT_NODE_PORT=8097 \
  DEPOT_NODE_PUBLIC_URL="$NODE2_BASE" \
  DEPOT_NODE_CAPACITY_BYTES=1048576 \
  DEPOT_GATEWAY_URL="$BASE" \
  DEPOT_LOCAL_ROOT="$LOCAL_ROOT2" \
  DEPOT_MOUNT_DIR="$MOUNT_DIR2" \
  "$NODE_BIN" >"$NODE2_LOG" 2>&1 &
NODE2_PID=$!

for nb in "$NODE1_BIND" "$NODE2_BIND"; do
  i=0
  while [ $i -lt 100 ]; do
    curl -s -m 1 -o /dev/null "http://$nb/healthz" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  if curl -s -m 1 -o /dev/null "http://$nb/healthz" 2>/dev/null; then
    ok "storage node serving on $nb"
  else
    bad "storage node never became healthy on $nb"
    printf '\nnode1 log:\n'; cat "$NODE1_LOG"
    printf '\nnode2 log:\n'; cat "$NODE2_LOG"
    exit 1
  fi
done

# ── 2. Health & stats on BOTH ports + static fallback ───────────────────────
http GET /healthz
expect_code "gateway GET /healthz -> 200" 200
check "gateway healthz ok" '"ok":true' "$BODY"
check "gateway healthz service" '"service":"depot"' "$BODY"

http GET /
expect_code "gateway GET / -> 200" 200
check "GET / is the v2.2 SPA shell" 'depot-ui-shell' "$BODY"

http GET /nope
expect_code "gateway GET /nope -> 200 SPA shell fallback" 200
check "unknown GET route falls back to the SPA shell" 'depot-ui-shell' "$BODY"

node1_http GET /healthz
expect_code "node-1 GET /healthz -> 200" 200
check "node-1 healthz node_id" "\"node_id\":\"$NODE1_ID\"" "$BODY"
node2_http GET /healthz
expect_code "node-2 GET /healthz -> 200" 200
check "node-2 healthz ok" '"ok":true' "$BODY"
check "node-2 healthz service" '"service":"depot-node"' "$BODY"
check "node-2 healthz node_id" "\"node_id\":\"$NODE2_ID\"" "$BODY"

node2_http GET /node/stats
expect_code "node-2 GET /node/stats -> 200" 200
check "node-2 stats local_ok" '"local_ok":true' "$BODY"
check "node-2 stats mount_ok (sentinel present)" '"mount_ok":true' "$BODY"
check "node-2 stats object unconfigured" '"object_configured":false' "$BODY"
check "node-2 stats node_id" "\"node_id\":\"$NODE2_ID\"" "$BODY"
check "node-2 stats capacity 1MiB" '"capacity_bytes":1048576' "$BODY"

node1_http GET /node/stats
expect_code "node-1 GET /node/stats -> 200" 200
check "node-1 stats local_ok" '"local_ok":true' "$BODY"
check "node-1 stats mount_ok false (UNMOUNTED)" '"mount_ok":false' "$BODY"
check "node-1 stats capacity 1KiB" '"capacity_bytes":1024' "$BODY"
check "node-1 stats starts with no reservations" '"active_reservations":0' "$BODY"
check "node-1 stats reserved_bytes 0" '"reserved_bytes":0' "$BODY"

http GET /api/stats
expect_code "gateway GET /api/stats -> 200" 200
check "stats starts empty" '"buckets":0' "$BODY"
check "stats default_node_id (fallback node)" "\"default_node_id\":\"$GW_NODE_ID\"" "$BODY"
check "stats default_node_url (fallback node)" "\"default_node_url\":\"$GW_NODE_URL\"" "$BODY"
check "stats tickets_minted starts 0" '"tickets_minted":0' "$BODY"
check "stats commits_recorded starts 0" '"commits_recorded":0' "$BODY"
check "stats auctions_run starts 0" '"auctions_run":0' "$BODY"

# The object plane is served anonymously (`anonymous: "public"` on the
# exposure) and its rows carry no `requires:`, so an `Authorization` header is
# never REQUIRED there — and when one IS presented the transport still resolves
# it: a valid operator bearer yields the same 200 snapshot (it is not refused),
# while an unresolvable bearer is refused 401 by the bearer source itself (the
# transport never ignores an `Authorization` header).
auth_get() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -H "$1" "$BASE/api/stats" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}
auth_get "Authorization: Bearer $OP_TOKEN"
expect_code "GET /api/stats with an operator Authorization header -> 200" 200
check "stats with a valid operator bearer still answers the snapshot" '"buckets":0' "$BODY"
auth_get "Authorization: Bearer definitely-not-the-token"
expect_code "GET /api/stats with an unknown bearer -> 401 (bearer source refuses it)" 401
check "unknown bearer refusal names the operator bearer" 'operator bearer token' "$BODY"

# ── 3. Bucket CRUD ──────────────────────────────────────────────────────────
http POST /api/buckets '{"name":"docs"}'
expect_code "POST /api/buckets -> 201" 201
check "bucket defaults to local" '"backend":"local"' "$BODY"
check "bucket default storage_class hot" '"storage_class":"hot"' "$BODY"

http GET /api/buckets/docs
expect_code "GET /api/buckets/docs -> 200" 200
check "bucket name round-trip" '"name":"docs"' "$BODY"

http POST /api/buckets '{"name":"docs"}'
expect_code "POST duplicate bucket -> 409 Conflict" 409

http PATCH /api/buckets/docs '{"storage_class":"cold","max_bytes":1048576}'
expect_code "PATCH /api/buckets/docs -> 200" 200
check "patched storage_class" '"storage_class":"cold"' "$BODY"
check "patched max_bytes" '"max_bytes":1048576' "$BODY"

# Vendor-neutral backend kinds on the wire: an "object" backend echoes back
# verbatim. The object tier is unconfigured in this smoke run, so this asserts
# the wire name round-trips (proto::BackendKind::Object <-> "object"), NOT a data
# write — the three kinds local/mount/object are each asserted somewhere here.
http PATCH /api/buckets/docs '{"backend":"object"}'
expect_code "PATCH backend -> object -> 200" 200
check "bucket backend object on the wire" '"backend":"object"' "$BODY"
http PATCH /api/buckets/docs '{"backend":"local"}'
expect_code "PATCH backend -> local -> 200" 200
check "bucket backend local on the wire" '"backend":"local"' "$BODY"

http GET /api/buckets
expect_code "GET /api/buckets -> 200" 200
check "bucket list total" '"total":1' "$BODY"

http POST /api/buckets '{"name":"BAD_NAME"}'
expect_code "POST bad bucket name -> 422 Invalid" 422
check "bad bucket name is Invalid" '"Invalid"' "$BODY"

# ── 4. Upload ticket -> direct raw PUT to the node -> catalog lists it ──────
PAYLOAD="hello depot e2e"
WANT_SHA=$(sha_of "$PAYLOAD")
PLEN=$(printf '%s' "$PAYLOAD" | wc -c | tr -d ' ')

http POST /api/uploads "{\"bucket\":\"docs\",\"key\":\"greeting.txt\",\"size\":$PLEN,\"sha256\":\"$WANT_SHA\",\"content_type\":\"text/plain\"}"
expect_code "POST /api/uploads -> 201" 201
check "upload ticket method PUT" '"method":"PUT"' "$BODY"
check "upload ticket node_id" "\"node_id\":\"$NODE_ID\"" "$BODY"
check "upload ticket backend local" '"backend":"local"' "$BODY"
check "local bucket routes to node-2 (1MiB headroom > 1KiB)" "\"node_id\":\"$NODE2_ID\"" "$BODY"
UPLOAD_URL=$(url_field "$BODY" upload_url)
check "upload_url targets node-2 (:8097)" "$NODE2_BASE/u/" "$UPLOAD_URL"

# ── v2.1 (c): minting a ticket WITHOUT uploading holds a reservation ─────────
# The award arrives over NATS just after the HTTP response, so poll for it.
i=0
while [ $i -lt 50 ]; do
  node2_http GET /node/stats
  [ "$(json_num "$BODY" auctions_won)" -ge 1 ] 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
RESERVED=$(json_num "$BODY" reserved_bytes)
ACTIVE=$(json_num "$BODY" active_reservations)
if [ "${RESERVED:-0}" -ge "$PLEN" ] && [ "${ACTIVE:-0}" -ge 1 ]; then
  ok "un-uploaded ticket holds node-2 reservation (reserved_bytes=$RESERVED, active_reservations=$ACTIVE)"
else
  bad "un-uploaded ticket should hold node-2 reservation (reserved_bytes=${RESERVED:-none}, active_reservations=${ACTIVE:-none})"
fi
WON=$(json_num "$BODY" auctions_won)
if [ "${WON:-0}" -ge 1 ]; then
  ok "node-2 auctions_won >= 1 (got $WON)"
else
  bad "node-2 auctions_won expected >= 1 (got ${WON:-none})"
fi

# ── v2.1 (b): node-1 bid, lost, and released its tentative hold ─────────────
node1_http GET /node/stats
expect_code "node-1 GET /node/stats after auction -> 200" 200
check "node-1 released its hold: reserved_bytes 0" '"reserved_bytes":0' "$BODY"
check "node-1 released its hold: active_reservations 0" '"active_reservations":0' "$BODY"
BIDS=$(json_num "$BODY" bids_sent)
if [ "${BIDS:-0}" -ge 1 ]; then
  ok "node-1 bid in the auction and lost (bids_sent=$BIDS, auctions_won=$(json_num "$BODY" auctions_won))"
else
  bad "node-1 bids_sent expected >= 1 (got ${BIDS:-none})"
fi

# Tampered signature -> 403.
BAD_SIG_URL=$(printf '%s' "$UPLOAD_URL" | sed 's/.$/X/')
put_raw "$BAD_SIG_URL" "$PAYLOAD"
expect_code "tampered upload sig -> 403" 403

# Tampered signed param (size) -> 403.
BAD_PARAM_URL=$(printf '%s' "$UPLOAD_URL" | sed "s/size=$PLEN/size=$((PLEN + 1))/")
put_raw "$BAD_PARAM_URL" "$PAYLOAD"
expect_code "tampered upload size param -> 403" 403

# Wrong body size -> 400.
put_raw "$UPLOAD_URL" "${PAYLOAD}!"
expect_code "upload body wrong size -> 400" 400

# Wrong sha256 (same length, different bytes) -> 400.
put_raw "$UPLOAD_URL" "hello depot e2f"
expect_code "upload body wrong sha256 -> 400" 400

if [ -f "$LOCAL_ROOT2/docs/greeting.txt" ]; then
  bad "rejected uploads must not write a blob"
else
  ok "rejected uploads wrote no blob and did not spend the ticket"
fi

# The real raw upload to the node -> 200 committed ObjectMeta.
put_raw "$UPLOAD_URL" "$PAYLOAD"
expect_code "PUT upload_url (raw body to the node) -> 200 committed" 200
check "commit meta id" '"id":"docs/greeting.txt"' "$BODY"
check "commit meta bucket" '"bucket":"docs"' "$BODY"
check "commit meta key" '"key":"greeting.txt"' "$BODY"
check "commit meta sha256" "\"sha256\":\"$WANT_SHA\"" "$BODY"
check "commit meta size" "\"size\":$PLEN" "$BODY"
check "commit meta node_id" "\"node_id\":\"$NODE_ID\"" "$BODY"
check "commit meta node_url points at node-2" "\"node_url\":\"$NODE2_BASE\"" "$BODY"

# ── v2.1 (c): committing the upload drops the reservation back to 0 ──────────
node2_http GET /node/stats
expect_code "node-2 GET /node/stats after commit -> 200" 200
check "node-2 reservation released after commit: reserved_bytes 0" '"reserved_bytes":0' "$BODY"
check "node-2 reservation released after commit: active_reservations 0" '"active_reservations":0' "$BODY"
check "node-2 used_bytes tracks the committed object" "\"used_bytes\":$PLEN" "$BODY"

# Catalog immediately lists the object (the node POSTed its CommitNotice).
http GET /api/buckets/docs/objects
expect_code "GET /api/buckets/docs/objects -> 200" 200
check "catalog immediately lists the object" '"key":"greeting.txt"' "$BODY"
check "object list total" '"total":1' "$BODY"

http GET /api/buckets/docs
check "bucket used_bytes tracks object" "\"used_bytes\":$PLEN" "$BODY"
check "bucket object_count tracks object" '"object_count":1' "$BODY"

http GET /api/stats
expect_code "GET /api/stats after commit -> 200" 200
check "stats objects 1" '"objects":1' "$BODY"
check "stats tickets_minted 1" '"tickets_minted":1' "$BODY"
check "stats commits_recorded 1" '"commits_recorded":1' "$BODY"
check "stats auctions_run 1 (one scatter-gather auction)" '"auctions_run":1' "$BODY"

# SHA-256 law on disk: the node stored the exact bytes.
STORED="$LOCAL_ROOT2/docs/greeting.txt"
if [ -f "$STORED" ]; then
  DISK_SHA=$(shasum -a 256 "$STORED" | cut -d' ' -f1)
  check "Local on-disk bytes hash to the recorded sha256" "$WANT_SHA" "$DISK_SHA"
else
  bad "Local payload missing at $STORED"
fi

# Replaying the same one-time upload ticket -> 410.
put_raw "$UPLOAD_URL" "$PAYLOAD"
expect_code "upload replay -> 410" 410
check "upload replay message" 'already spent' "$BODY"

# ── 5. Duplicate idempotency_key -> 409, pre-upload quota -> 422 ────────────
IDEM_PAYLOAD="one"
IDEM_SHA=$(sha_of "$IDEM_PAYLOAD")
http POST /api/uploads "{\"bucket\":\"docs\",\"key\":\"idem.txt\",\"size\":3,\"sha256\":\"$IDEM_SHA\",\"idempotency_key\":\"k-1\"}"
expect_code "POST /api/uploads with idempotency_key -> 201" 201
http POST /api/uploads "{\"bucket\":\"docs\",\"key\":\"idem2.txt\",\"size\":3,\"sha256\":\"$IDEM_SHA\",\"idempotency_key\":\"k-1\"}"
expect_code "POST /api/uploads duplicate idempotency_key -> 409 Conflict" 409
check "duplicate idempotency message" 'duplicate idempotency key' "$BODY"

http POST /api/buckets '{"name":"tiny","max_bytes":10}'
expect_code "POST tiny bucket (max_bytes 10) -> 201" 201
BIG_PAYLOAD="0123456789X"
BIG_SHA=$(sha_of "$BIG_PAYLOAD")
http POST /api/uploads "{\"bucket\":\"tiny\",\"key\":\"big.txt\",\"size\":11,\"sha256\":\"$BIG_SHA\"}"
expect_code "POST /api/uploads over quota -> 422 QuotaExceeded" 422
check "pre-upload quota error kind" '"QuotaExceeded"' "$BODY"
http GET /api/objects/tiny/big.txt
expect_code "quota-rejected upload minted no object -> 404" 404

OK_PAYLOAD="0123456789"
OK_SHA=$(sha_of "$OK_PAYLOAD")
http POST /api/uploads "{\"bucket\":\"tiny\",\"key\":\"ok.txt\",\"size\":10,\"sha256\":\"$OK_SHA\"}"
expect_code "POST /api/uploads exactly at quota -> 201" 201
TINY_URL=$(url_field "$BODY" upload_url)
put_raw "$TINY_URL" "$OK_PAYLOAD"
expect_code "PUT exactly-at-quota object -> 200" 200

# ── 6. Download ticket -> direct GET on the node -> exact bytes + ETag ──────
http GET /api/objects/docs/greeting.txt
expect_code "GET /api/objects/docs/greeting.txt -> 200" 200
check "download ticket method GET" '"method":"GET"' "$BODY"
check "download meta sha256" "\"sha256\":\"$WANT_SHA\"" "$BODY"
check "download ticket node_id is node-2" "\"node_id\":\"$NODE2_ID\"" "$BODY"
DL_URL=$(url_field "$BODY" download_url)
check "download_url targets node-2 (:8097)" "$NODE2_BASE/d/" "$DL_URL"

dl_get "$DL_URL"
expect_code "GET download_url (direct from the node) -> 200" 200
printf '%s' "$PAYLOAD" > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "download returns the exact bytes"
else
  bad "download bytes differ from the uploaded payload"
fi
if grep -q "ETag: \"$WANT_SHA\"" "$TMP_HDR"; then
  ok "download carries the sha256 ETag"
else
  bad "download ETag missing (wanted ETag: \"$WANT_SHA\")"
fi

# Replaying the same one-time download ticket -> 410.
dl_get "$DL_URL"
expect_code "download replay -> 410" 410

# Tampered download signature -> 403.
BAD_DL_URL=$(printf '%s' "$DL_URL" | sed 's/.$/X/')
dl_get "$BAD_DL_URL"
expect_code "tampered download sig -> 403" 403

http GET /api/objects/docs/nope.txt
expect_code "GET missing object -> 404" 404

# ── 7. Mount round-trip, then unmounted -> 503 BackendDown ──────────────────
http POST /api/buckets '{"name":"share","backend":"mount"}'
expect_code "POST mount bucket -> 201" 201
check "bucket backend mount" '"backend":"mount"' "$BODY"

MOUNT_PAYLOAD="mount mounted data"
MOUNT_SHA=$(sha_of "$MOUNT_PAYLOAD")
MOUNT_LEN=$(printf '%s' "$MOUNT_PAYLOAD" | wc -c | tr -d ' ')
http POST /api/uploads "{\"bucket\":\"share\",\"key\":\"report.txt\",\"size\":$MOUNT_LEN,\"sha256\":\"$MOUNT_SHA\",\"content_type\":\"text/plain\"}"
expect_code "POST /api/uploads (mount bucket) -> 201" 201
check "upload ticket backend mount" '"backend":"mount"' "$BODY"
check "mount bucket routes to node-2 (only mounted node)" "\"node_id\":\"$NODE2_ID\"" "$BODY"
MOUNT_URL=$(url_field "$BODY" upload_url)
check "mount upload_url targets node-2 (:8097)" "$NODE2_BASE/u/" "$MOUNT_URL"
put_raw "$MOUNT_URL" "$MOUNT_PAYLOAD"
expect_code "PUT mount upload_url -> 200" 200
check "mount put sha256" "\"sha256\":\"$MOUNT_SHA\"" "$BODY"

if [ -f "$MOUNT_DIR2/share/report.txt" ]; then
  ok "Mount payload landed on node-2's mount"
else
  bad "Mount payload missing on node-2's mount at $MOUNT_DIR2/share/report.txt"
fi

http GET /api/objects/share/report.txt
expect_code "GET /api/objects/share/report.txt -> 200" 200
MDL_URL=$(url_field "$BODY" download_url)
dl_get "$MDL_URL"
expect_code "GET mount download_url -> 200" 200
printf '%s' "$MOUNT_PAYLOAD" > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "mount download returns the exact bytes"
else
  bad "mount download bytes differ"
fi
if grep -q "ETag: \"$MOUNT_SHA\"" "$TMP_HDR"; then
  ok "mount download carries the sha256 ETag"
else
  bad "mount download ETag missing"
fi

# Unmount: rename node-2's sentinel away (the mount-liveness law keys on it).
mv "$MOUNT_DIR2/.depot-mounted" "$MOUNT_DIR2/.depot-mounted.off"

# The control plane never touches storage: metadata and ticket minting still work.
http GET /api/objects/share/report.txt
expect_code "GET object metadata while unmounted -> 200 (control plane intact)" 200
UNMOUNT_URL=$(url_field "$BODY" download_url)
dl_get "$UNMOUNT_URL"
expect_code "GET download_url on UNMOUNTED mount -> 503 BackendDown" 503
check "unmounted mount error message" 'mount unavailable' "$(cat "$TMP_BODY")"

node2_http GET /node/stats
expect_code "node-2 GET /node/stats while unmounted -> 200" 200
check "node-2 stats mount_ok false while unmounted" '"mount_ok":false' "$BODY"
check "node-2 stats local_ok still true" '"local_ok":true' "$BODY"

# The catalog was NOT corrupted by the failed transfer.
http GET /api/buckets/share/objects
expect_code "catalog intact while mount is down -> 200" 200
check "catalog still lists the mount object" '"key":"report.txt"' "$BODY"
check "catalog object list total" '"total":1' "$BODY"
http GET /api/buckets/share
check "bucket object_count intact while mount is down" '"object_count":1' "$BODY"
check "bucket used_bytes intact while mount is down" "\"used_bytes\":$MOUNT_LEN" "$BODY"

# Remount -> the backend comes back (liveness is dynamic, not cached).
mv "$MOUNT_DIR2/.depot-mounted.off" "$MOUNT_DIR2/.depot-mounted"
http GET /api/objects/share/report.txt
expect_code "GET /api/objects/share/report.txt after remount -> 200" 200
RE_URL=$(url_field "$BODY" download_url)
dl_get "$RE_URL"
expect_code "GET download_url after remount -> 200" 200

# ── 8. Gateway restart reloads the catalog and mints fresh download URLs ────
kill "$GW_PID" 2>/dev/null
wait "$GW_PID" 2>/dev/null
GW_PID=""
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null || break
  sleep 0.1
  i=$((i + 1))
done

DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_CATALOG_FILE="$CAT_FILE" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_URL="$GW_NODE_URL" \
  DEPOT_NODE_ID="$GW_NODE_ID" \
  DEPOT_OPERATOR_TOKEN="$OP_TOKEN" \
  DEPOT_UI_DIR="$UI_DIR" \
  "$GW_BIN" >"$GW_LOG" 2>&1 &
GW_PID=$!

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  ok "gateway restarted on $BIND with DEPOT_CATALOG_FILE"
else
  bad "gateway did not restart on $BIND"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  exit 1
fi

http GET /api/stats
expect_code "GET /api/stats after restart -> 200" 200
check "reloaded catalog buckets" '"buckets":3' "$BODY"
check "reloaded catalog objects" '"objects":3' "$BODY"
check "fresh gateway process starts at tickets_minted 0" '"tickets_minted":0' "$BODY"

http GET /api/buckets/docs/objects
expect_code "GET /api/buckets/docs/objects after restart -> 200" 200
check "reloaded catalog still lists docs/greeting.txt" '"key":"greeting.txt"' "$BODY"

http GET /api/objects/docs/greeting.txt
expect_code "GET fresh download ticket after restart -> 200" 200
NEW_DL=$(url_field "$BODY" download_url)
dl_get "$NEW_DL"
expect_code "GET fresh download_url after restart -> 200" 200
printf '%s' "$PAYLOAD" > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "restarted gateway download returns the exact bytes"
else
  bad "restarted gateway download bytes differ"
fi
if grep -q "ETag: \"$WANT_SHA\"" "$TMP_HDR"; then
  ok "restarted gateway download carries the sha256 ETag"
else
  bad "restarted gateway download ETag missing"
fi

# ── 9. DELETE -> async blob removal on node-2's local root over NATS ────────
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE /api/objects/docs/greeting.txt -> 204" 204
http GET /api/objects/docs/greeting.txt
expect_code "GET deleted object -> 404" 404
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE already-deleted object -> 404" 404

# Async blob removal: the gateway publishes ObjectChanged "deleted" on NATS and
# the winning node (node-2) purges the blob on its subscription.
i=0
while [ $i -lt 50 ]; do
  [ -f "$LOCAL_ROOT2/docs/greeting.txt" ] || break
  sleep 0.1
  i=$((i + 1))
done
if [ -f "$LOCAL_ROOT2/docs/greeting.txt" ]; then
  bad "async blob removal did not purge \$LOCAL_ROOT2/docs/greeting.txt"
else
  ok "async blob removal purged the local blob on node-2"
fi

node2_http GET /node/stats
expect_code "node-2 GET /node/stats after delete -> 200" 200
UPLOADS_DONE=$(printf '%s' "$BODY" | sed -n 's/.*"uploads_completed":\([0-9]*\).*/\1/p')
if [ "${UPLOADS_DONE:-0}" -ge 1 ]; then
  ok "node-2 stats uploads_completed >= 1 (got $UPLOADS_DONE)"
else
  bad "node-2 stats uploads_completed expected >= 1 (got ${UPLOADS_DONE:-none})"
fi
DELETE_EVENTS=$(printf '%s' "$BODY" | sed -n 's/.*"delete_events":\([0-9]*\).*/\1/p')
if [ "${DELETE_EVENTS:-0}" -ge 1 ]; then
  ok "node-2 stats delete_events >= 1 (got $DELETE_EVENTS)"
else
  bad "node-2 stats delete_events expected >= 1 (got ${DELETE_EVENTS:-none})"
fi
PUT_EVENTS=$(printf '%s' "$BODY" | sed -n 's/.*"put_events":\([0-9]*\).*/\1/p')
if [ "${PUT_EVENTS:-0}" -ge 3 ]; then
  ok "node-2 stats put_events >= 3 (got $PUT_EVENTS)"
else
  bad "node-2 stats put_events expected >= 3 (got ${PUT_EVENTS:-none})"
fi

http GET /api/buckets/docs
check "bucket used_bytes drops after delete" '"used_bytes":0' "$BODY"
check "bucket object_count drops after delete" '"object_count":0' "$BODY"

# ── 10. Bucket delete laws ─────────────────────────────────────────────────
http DELETE /api/buckets/share
expect_code "DELETE non-empty bucket -> 409 Conflict" 409

http DELETE /api/buckets/docs
expect_code "DELETE now-empty docs bucket -> 204" 204
http GET /api/buckets/docs
expect_code "GET deleted bucket -> 404" 404

http DELETE /api/objects/tiny/ok.txt
expect_code "DELETE tiny's object -> 204" 204
http DELETE /api/buckets/tiny
expect_code "DELETE now-empty tiny bucket -> 204" 204
http GET /api/buckets/tiny
expect_code "GET deleted tiny bucket -> 404" 404

# ── 11. v2.1 (d) Failover: stop node-2, a small upload routes to node-1 ─────
http POST /api/buckets '{"name":"fo"}'
expect_code "POST failover bucket -> 201" 201

kill "$NODE2_PID" 2>/dev/null
wait "$NODE2_PID" 2>/dev/null
NODE2_PID=""
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$NODE2_BASE/healthz" 2>/dev/null || break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$NODE2_BASE/healthz" 2>/dev/null; then
  bad "node-2 still answering after stop"
else
  ok "node-2 stopped (its bids are gone from the auction)"
fi

# node-1 has 1KiB capacity, so the failover upload must be <= 1024 bytes.
FO_PAYLOAD="failover"
FO_SHA=$(sha_of "$FO_PAYLOAD")
FO_LEN=$(printf '%s' "$FO_PAYLOAD" | wc -c | tr -d ' ')
http POST /api/uploads "{\"bucket\":\"fo\",\"key\":\"fo.txt\",\"size\":$FO_LEN,\"sha256\":\"$FO_SHA\"}"
expect_code "POST /api/uploads with node-2 down -> 201" 201
check "failover routes to node-1 (:8096)" "\"node_id\":\"$NODE1_ID\"" "$BODY"
FO_URL=$(url_field "$BODY" upload_url)
check "failover upload_url targets node-1" "$NODE1_BASE/u/" "$FO_URL"
put_raw "$FO_URL" "$FO_PAYLOAD"
expect_code "PUT failover upload_url on node-1 -> 200" 200
check "failover commit node_id is node-1" "\"node_id\":\"$NODE1_ID\"" "$BODY"
check "failover commit node_url is node-1" "\"node_url\":\"$NODE1_BASE\"" "$BODY"

if [ -f "$LOCAL_ROOT1/fo/fo.txt" ]; then
  ok "failover blob landed on node-1's local root"
else
  bad "failover blob missing at $LOCAL_ROOT1/fo/fo.txt"
fi

http GET /api/objects/fo/fo.txt
expect_code "GET failover download ticket -> 200" 200
FO_DL=$(url_field "$BODY" download_url)
check "failover download_url targets node-1" "$NODE1_BASE/d/" "$FO_DL"
dl_get "$FO_DL"
expect_code "GET failover download_url from node-1 -> 200" 200
printf '%s' "$FO_PAYLOAD" > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "failover download returns the exact bytes"
else
  bad "failover download bytes differ"
fi

node1_http GET /node/stats
expect_code "node-1 GET /node/stats after failover -> 200" 200
WON1=$(json_num "$BODY" auctions_won)
if [ "${WON1:-0}" -ge 1 ]; then
  ok "node-1 won the failover auction (auctions_won=$WON1)"
else
  bad "node-1 auctions_won expected >= 1 after failover (got ${WON1:-none})"
fi
check "node-1 reservation released after failover commit" '"reserved_bytes":0' "$BODY"
check "node-1 active_reservations 0 after failover commit" '"active_reservations":0' "$BODY"
check "node-1 used_bytes tracks the failover object" "\"used_bytes\":$FO_LEN" "$BODY"

# ── 11b. v2.2 Declarative admin plane (requires: [admin]), Prometheus ───────
# /metrics, static UI — no /admin/v1/events SSE endpoint survives.
# admin_get <curl-args...> -> sets CODE (and fills TMP_HDR / TMP_BODY)
admin_get() {
  CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' "$@" 2>/dev/null)
}
# hdr_has <needle> — case-insensitive header presence in TMP_HDR
hdr_has() { grep -qi -- "$1" "$TMP_HDR" 2>/dev/null; }
# body_has <needle> — literal body presence in TMP_BODY
body_has() { grep -qF -- "$1" "$TMP_BODY" 2>/dev/null; }

# 11b-1. Admin plane is a declarative `DepotApi` row with `requires: [admin]`,
# enforced by the exposure's `principals:` (OperatorBearer) and `roles:`
# (AdminRoles): an anonymous caller arrives as the `public` principal, which
# holds no `admin` role, so the transport refuses it 403; a wrong bearer is
# refused 401 by OperatorBearer; the operator bearer is 200.
admin_get "$BASE/admin/v1/status"
expect_code "GET /admin/v1/status anonymous (no admin role) -> 403" 403
if body_has '"requires":["admin"]'; then
  ok "anonymous status refusal names the admin role requirement"
else
  bad "anonymous status refusal missing requires:[admin]"
fi
admin_get -H "Authorization: Bearer wrong-token" "$BASE/admin/v1/status"
expect_code "GET /admin/v1/status with wrong token -> 401" 401
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/status"
expect_code "GET /admin/v1/status with operator token -> 200" 200
if body_has '"auth_required":true'; then
  ok "admin status reports auth_required:true"
else
  bad "admin status missing auth_required:true"
fi
if body_has '"ui_enabled":true'; then
  ok "admin status reports ui_enabled:true"
else
  bad "admin status missing ui_enabled:true"
fi
if body_has '"buckets":'; then
  ok "admin status carries the buckets summary"
else
  bad "admin status missing buckets summary"
fi
if body_has '"known_nodes":'; then
  ok "admin status carries known_nodes"
else
  bad "admin status missing known_nodes"
fi

# 11b-2. Admin node roster (declarative `requires: [admin]` row).
admin_get "$BASE/admin/v1/nodes"
expect_code "GET /admin/v1/nodes anonymous (no admin role) -> 403" 403
admin_get -H "Authorization: Bearer wrong-token" "$BASE/admin/v1/nodes"
expect_code "GET /admin/v1/nodes with wrong token -> 401" 401
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/nodes"
expect_code "GET /admin/v1/nodes with operator token -> 200" 200
if body_has '"nodes":['; then
  ok "admin nodes returns a nodes array"
else
  bad "admin nodes missing nodes array"
fi
if body_has '"node_id":"node-1"'; then
  ok "admin nodes lists node-1"
else
  bad "admin nodes missing node-1"
fi
if body_has '"last_seen":'; then
  ok "admin nodes reports last_seen heartbeats"
else
  bad "admin nodes missing last_seen"
fi

# 11b-3. The redundant /admin/v1/events SSE endpoint is REMOVED: no DepotApi
# row claims it, so it is 404 (the mounted ws::Hub at /admin/v1/ws is the one
# live feed), and the SSE content type appears on nothing.
admin_get "$BASE/admin/v1/events"
expect_code "GET /admin/v1/events (removed SSE endpoint) -> 404" 404
if hdr_has 'text/event-stream'; then
  bad "GET /admin/v1/events still advertises text/event-stream"
else
  ok "GET /admin/v1/events advertises no text/event-stream (SSE is gone)"
fi

# 11b-4. Prometheus /metrics is unauthenticated (scrapers need no bearer).
admin_get "$BASE/metrics"
expect_code "GET /metrics without auth -> 200" 200
if hdr_has 'text/plain'; then
  ok "GET /metrics advertises text/plain"
else
  bad "GET /metrics missing text/plain content-type"
fi
for m in depot_buckets depot_objects depot_auctions_run depot_known_nodes; do
  if body_has "$m"; then
    ok "GET /metrics exports $m"
  else
    bad "GET /metrics missing $m"
  fi
done

# 11b-5. Single-origin static SPA UI.
admin_get "$BASE/"
expect_code "GET / -> 200" 200
if hdr_has 'text/html'; then
  ok "GET / served as text/html"
else
  bad "GET / not text/html"
fi
if hdr_has 'cache-control: no-cache'; then
  ok "GET / is Cache-Control: no-cache (shell never stale)"
else
  bad "GET / missing Cache-Control: no-cache"
fi
if body_has 'depot-ui-shell'; then
  ok "GET / returns the depot-ui-shell document"
else
  bad "GET / body missing depot-ui-shell"
fi

admin_get "$BASE/buckets/view"
expect_code "GET /buckets/view (SPA route) -> 200" 200
if hdr_has 'text/html'; then
  ok "SPA route /buckets/view served as text/html"
else
  bad "SPA route /buckets/view not text/html"
fi
if hdr_has 'cache-control: no-cache'; then
  ok "SPA route /buckets/view is Cache-Control: no-cache"
else
  bad "SPA route /buckets/view missing Cache-Control: no-cache"
fi
if body_has 'depot-ui-shell'; then
  ok "SPA route /buckets/view falls back to the shell"
else
  bad "SPA route /buckets/view did not return the shell"
fi

admin_get "$BASE/assets/app.js"
expect_code "GET /assets/app.js -> 200" 200
if hdr_has 'javascript'; then
  ok "GET /assets/app.js served as javascript"
else
  bad "GET /assets/app.js not javascript"
fi
if hdr_has 'cache-control: public, max-age=31536000, immutable'; then
  ok "GET /assets/app.js is immutably cacheable"
else
  bad "GET /assets/app.js missing immutable Cache-Control"
fi
if body_has 'depot-ui'; then
  ok "GET /assets/app.js returns the app bundle"
else
  bad "GET /assets/app.js body missing depot-ui"
fi

admin_get "$BASE/assets/font.woff2"
expect_code "GET /assets/font.woff2 -> 200" 200
if hdr_has 'font/woff2'; then
  ok "GET /assets/font.woff2 served as font/woff2"
else
  bad "GET /assets/font.woff2 not font/woff2"
fi
if hdr_has 'cache-control: public, max-age=31536000, immutable'; then
  ok "GET /assets/font.woff2 is immutably cacheable"
else
  bad "GET /assets/font.woff2 missing immutable Cache-Control"
fi
if cmp -s "$TMP_BODY" "$UI_DIR/assets/font.woff2"; then
  ok "GET /assets/font.woff2 is byte-exact (embedded NUL bytes survive)"
else
  bad "GET /assets/font.woff2 bytes differ from the on-disk fixture"
fi

admin_get "$BASE/assets/missing.js"
expect_code "GET /assets/missing.js -> 404" 404

TRAV=$(curl -s -m 10 --path-as-is -o /dev/null -w '%{http_code}' "$BASE/../etc/passwd" 2>/dev/null)
if [ "$TRAV" = "400" ] || [ "$TRAV" = "404" ]; then
  ok "path traversal /../etc/passwd rejected (status $TRAV)"
else
  bad "path traversal /../etc/passwd expected 400/404, got [$TRAV]"
fi

# ── 11c. Transfer completeness (HEAD, 304, 416, Range/206 binary NUL) + /admin/v1/activity
# A 16-byte binary payload with 3 embedded NUL bytes: ABC NUL DEF NUL GHI NUL JKL!
BIN_FILE=$(mktemp /tmp/depot-smoke-bin.XXXXXX)
printf 'ABC\000DEF\000GHI\000JKL!' > "$BIN_FILE"
BIN_SHA=$(shasum -a 256 "$BIN_FILE" | cut -d' ' -f1)

http POST /api/uploads "{\"bucket\":\"fo\",\"key\":\"bin.dat\",\"size\":16,\"sha256\":\"$BIN_SHA\"}"
expect_code "POST /api/uploads bin.dat (16B, 3 NULs) -> 201" 201
BIN_UP=$(url_field "$BODY" upload_url)
CODE=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X PUT --data-binary "@$BIN_FILE" "$BIN_UP" 2>/dev/null)
expect_code "PUT binary NUL payload via upload_url -> 200" 200

http GET /api/objects/fo/bin.dat
expect_code "GET /api/objects/fo/bin.dat ticket -> 200" 200
BIN_DL=$(url_field "$BODY" download_url)

# 11c-1. HEAD: 200 with an empty body (0 bytes downloaded), and it does NOT spend the ticket.
HEAD_OUT=$(curl -s -m 10 -I -D "$TMP_HDR" -o /dev/null -w '%{http_code}:%{size_download}' "$BIN_DL" 2>/dev/null)
if [ "$HEAD_OUT" = "200:0" ]; then
  ok "HEAD download_url -> 200 with an empty body (200:0)"
else
  bad "HEAD download_url expected [200:0], got [$HEAD_OUT]"
fi
if hdr_has 'accept-ranges: bytes'; then
  ok "HEAD download_url advertises Accept-Ranges: bytes"
else
  bad "HEAD download_url missing Accept-Ranges: bytes"
fi
if hdr_has 'content-length: 16'; then
  ok "HEAD download_url reports Content-Length: 16"
else
  bad "HEAD download_url missing Content-Length: 16"
fi
if hdr_has "etag: \"$BIN_SHA\""; then
  ok "HEAD download_url reports ETag of the binary object"
else
  bad "HEAD download_url missing ETag $BIN_SHA"
fi

# 11c-2. If-None-Match -> 304 with no body (also does NOT spend the ticket).
# Truncate TMP_BODY first: curl leaves an -o file untouched when the response
# carries no body, so a stale body from an earlier check would otherwise linger.
: > "$TMP_BODY"
CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' \
  -H "If-None-Match: \"$BIN_SHA\"" "$BIN_DL" 2>/dev/null)
expect_code "GET download_url with If-None-Match -> 304" 304
if hdr_has "etag: \"$BIN_SHA\""; then
  ok "304 response repeats the ETag"
else
  bad "304 response missing ETag $BIN_SHA"
fi
if [ ! -s "$TMP_BODY" ]; then
  ok "304 response body is empty (0 bytes)"
else
  bad "304 response body is not empty"
fi

# 11c-3. Out-of-bounds Range -> 416 with Content-Range: bytes */16 (still no ticket spent).
CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' \
  -H "Range: bytes=9999-" "$BIN_DL" 2>/dev/null)
expect_code "GET download_url with Range: bytes=9999- -> 416" 416
if hdr_has 'content-range: bytes \*/16'; then
  ok "416 response reports Content-Range: bytes */16"
else
  bad "416 response missing Content-Range: bytes */16"
fi

# 11c-4. Valid Range: bytes=0-5 -> 206 with a NUL-safe slice (this SPENDS the ticket).
CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' \
  -H "Range: bytes=0-5" "$BIN_DL" 2>/dev/null)
expect_code "GET download_url with Range: bytes=0-5 -> 206" 206
if hdr_has 'content-range: bytes 0-5/16'; then
  ok "206 response reports Content-Range: bytes 0-5/16"
else
  bad "206 response missing Content-Range: bytes 0-5/16"
fi
if hdr_has 'accept-ranges: bytes'; then
  ok "206 response advertises Accept-Ranges: bytes"
else
  bad "206 response missing Accept-Ranges: bytes"
fi
if hdr_has "etag: \"$BIN_SHA\""; then
  ok "206 response reports the ETag"
else
  bad "206 response missing ETag $BIN_SHA"
fi
printf 'ABC\000DE' > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "206 slice bytes=0-5 is byte-exact (embedded NUL survives)"
else
  bad "206 slice bytes=0-5 bytes differ from ABC\\0DE"
fi

# 11c-5. The ticket was spent by the 206: replaying it is 410 Gone.
dl_get "$BIN_DL"
expect_code "replay of a 206-spent ticket -> 410" 410

# 11c-6. Suffix Range: bytes=-4 on a fresh ticket -> the last 4 bytes (JKL!).
http GET /api/objects/fo/bin.dat
expect_code "GET /api/objects/fo/bin.dat fresh ticket -> 200" 200
BIN_DL2=$(url_field "$BODY" download_url)
CODE=$(curl -s -m 10 -D "$TMP_HDR" -o "$TMP_BODY" -w '%{http_code}' \
  -H "Range: bytes=-4" "$BIN_DL2" 2>/dev/null)
expect_code "GET fresh download_url with Range: bytes=-4 -> 206" 206
if hdr_has 'content-range: bytes 12-15/16'; then
  ok "suffix 206 response reports Content-Range: bytes 12-15/16"
else
  bad "suffix 206 response missing Content-Range: bytes 12-15/16"
fi
printf 'JKL!' > "$EXPECT_FILE"
if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
  ok "suffix 206 slice bytes=-4 is byte-exact (JKL!)"
else
  bad "suffix 206 slice bytes=-4 bytes differ from JKL!"
fi

# 11c-7. Gateway activity ring is a declarative `requires: [admin]` row (403
# for the anonymous `public` principal, 401 for a bad bearer, 200 for the
# operator bearer) and records what this run did.
http GET /admin/v1/activity
expect_code "GET /admin/v1/activity anonymous (no admin role) -> 403" 403
admin_get -H "Authorization: Bearer wrong-token" "$BASE/admin/v1/activity"
expect_code "GET /admin/v1/activity with wrong token -> 401" 401
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/activity"
expect_code "GET /admin/v1/activity with operator token -> 200" 200
if body_has '"entries":['; then
  ok "activity ring reports an entries array"
else
  bad "activity ring missing \"entries\":["
fi
if body_has '"total":'; then
  ok "activity ring reports a total counter"
else
  bad "activity ring missing \"total\":"
fi
if body_has '"kind":"bucket_created"'; then
  ok "activity ring recorded bucket_created"
else
  bad "activity ring missing kind bucket_created"
fi
if body_has '"kind":"put"'; then
  ok "activity ring recorded put"
else
  bad "activity ring missing kind put"
fi
if body_has '"bucket":"fo"'; then
  ok "activity ring entries carry bucket fo"
else
  bad "activity ring entries missing bucket fo"
fi

# ── 11d. v2.3 Multipart upload sessions (DIRECTION.md §1) ───────────────────
# Live end-to-end multipart contract: the gateway mints the session, part,
# complete and abort tickets; the winning storage node stages the parts
# atomically, assembles them NUL-safely, verifies size + sha256, commits the
# blob and purges the staged parts on BOTH complete and abort.
#
# node-2 was stopped in section 11, so every session here routes to node-1
# (:8096, local backend, 1KiB capacity) — keep the payloads small.

# abs_call <method> <absolute-url> -> sets CODE and BODY (node URL, no prefix)
abs_call() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# put_file <absolute-url> <file> -> sets CODE and BODY (binary body from disk)
put_file() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X PUT --data-binary "@$2" "$1" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# tamper_sig <signed-url> — flip the final hex digit of the trailing sig value
tamper_sig() {
  case "$1" in
    *0) printf '%s' "$1" | sed 's/0$/1/' ;;
    *)  printf '%s' "$1" | sed 's/.$/0/' ;;
  esac
}

# 3 binary parts carrying embedded NUL bytes (3 + 3 + 4 = 10 bytes assembled).
MP1=$(mktemp /tmp/depot-smoke-mp1.XXXXXX)
MP2=$(mktemp /tmp/depot-smoke-mp2.XXXXXX)
MP3=$(mktemp /tmp/depot-smoke-mp3.XXXXXX)
MP3_WRONG=$(mktemp /tmp/depot-smoke-mp3w.XXXXXX)
MP_CAT=$(mktemp /tmp/depot-smoke-mpcat.XXXXXX)
printf 'A\000B'   > "$MP1"
printf '\000\000\000' > "$MP2"
printf 'X\000Y!'  > "$MP3"
printf 'X\000Y?'  > "$MP3_WRONG"
cat "$MP1" "$MP2" "$MP3" > "$MP_CAT"
MP1_LEN=$(wc -c < "$MP1" | tr -d ' ')
MP2_LEN=$(wc -c < "$MP2" | tr -d ' ')
MP3_LEN=$(wc -c < "$MP3" | tr -d ' ')
MP_TOTAL=$(wc -c < "$MP_CAT" | tr -d ' ')
MP1_SHA=$(shasum -a 256 "$MP1" | cut -d' ' -f1)
MP2_SHA=$(shasum -a 256 "$MP2" | cut -d' ' -f1)
MP3_SHA=$(shasum -a 256 "$MP3" | cut -d' ' -f1)
MP3_WRONG_SHA=$(shasum -a 256 "$MP3_WRONG" | cut -d' ' -f1)
MP_SHA=$(shasum -a 256 "$MP_CAT" | cut -d' ' -f1)

# 11d-1. Create the session: POST /api/multipart -> 201 with an upload_id.
http POST /api/multipart "{\"bucket\":\"fo\",\"key\":\"mp.bin\",\"content_type\":\"application/octet-stream\",\"expected_size\":$MP_TOTAL}"
expect_code "POST /api/multipart -> 201" 201
MP_UID=$(url_field "$BODY" upload_id)
if [ -n "$MP_UID" ]; then
  ok "multipart session carries an upload_id ($MP_UID)"
else
  bad "POST /api/multipart returned no upload_id"
fi
check "multipart session routes to the surviving node-1" "\"node_id\":\"$NODE1_ID\"" "$BODY"
check "multipart session reports its backend" '"backend":"local"' "$BODY"
check "multipart session reports the node base URL" "\"node_url\":\"$NODE1_BASE\"" "$BODY"

# 11d-2. Part 1: mint the ticket, PUT the NUL-bearing body, then replay it.
http POST "/api/multipart/$MP_UID/parts" "{\"part_number\":1,\"size\":$MP1_LEN,\"sha256\":\"$MP1_SHA\"}"
expect_code "POST /api/multipart/$MP_UID/parts (part 1) -> 200" 200
MP_P1_URL=$(url_field "$BODY" upload_url)
check "part 1 ticket is a PUT" '"method":"PUT"' "$BODY"
check "part 1 upload_url targets the node's /mp/<id>/1" "$NODE1_BASE/mp/$MP_UID/1?" "$MP_P1_URL"
check "part 1 upload_url carries the signed ticket" 'ticket_id=' "$MP_P1_URL"

put_file "$MP_P1_URL" "$MP1"
expect_code "PUT part 1 (3 bytes with an embedded NUL) -> 200" 200
check "part 1 stage reports the upload_id" "\"upload_id\":\"$MP_UID\"" "$BODY"
check "part 1 stage reports the part number" '"part_number":1' "$BODY"

if [ -f "$LOCAL_ROOT1/.multipart/$MP_UID/part-1" ]; then
  ok "part 1 staged atomically at \$LOCAL_ROOT1/.multipart/$MP_UID/part-1"
else
  bad "staged part 1 missing at $LOCAL_ROOT1/.multipart/$MP_UID/part-1"
fi
if [ ! -f "$LOCAL_ROOT1/.multipart/$MP_UID/part-1.tmp" ]; then
  ok "no .tmp remnant left behind by the atomic part stage"
else
  bad "staged part 1 .tmp remnant still present"
fi

# 11d-3. Replay of the spent part ticket -> 410 Gone.
put_file "$MP_P1_URL" "$MP1"
expect_code "replay of the spent part-1 ticket -> 410" 410

# 11d-4. Tampered part signature -> 403 (and the ticket stays live).
http POST "/api/multipart/$MP_UID/parts" "{\"part_number\":2,\"size\":$MP2_LEN,\"sha256\":\"$MP2_SHA\"}"
expect_code "POST /api/multipart/$MP_UID/parts (part 2) -> 200" 200
MP_P2_URL=$(url_field "$BODY" upload_url)
MP_P2_BAD=$(tamper_sig "$MP_P2_URL")
put_file "$MP_P2_BAD" "$MP2"
expect_code "PUT part 2 with a tampered ticket signature -> 403" 403
put_file "$MP_P2_URL" "$MP2"
expect_code "PUT part 2 (3 NUL bytes) with the genuine ticket -> 200" 200

# 11d-5. Wrong part sha256 -> 400 (size matches, digest does not).
http POST "/api/multipart/$MP_UID/parts" "{\"part_number\":3,\"size\":$MP3_LEN,\"sha256\":\"$MP3_WRONG_SHA\"}"
expect_code "POST /api/multipart/$MP_UID/parts (part 3, wrong sha) -> 200" 200
MP_P3_WRONG_URL=$(url_field "$BODY" upload_url)
put_file "$MP_P3_WRONG_URL" "$MP3"
expect_code "PUT part 3 whose body sha256 disagrees with the ticket -> 400" 400

# 11d-6. Part 3 with the real sha256.
http POST "/api/multipart/$MP_UID/parts" "{\"part_number\":3,\"size\":$MP3_LEN,\"sha256\":\"$MP3_SHA\"}"
expect_code "POST /api/multipart/$MP_UID/parts (part 3) -> 200" 200
MP_P3_URL=$(url_field "$BODY" upload_url)
put_file "$MP_P3_URL" "$MP3"
expect_code "PUT part 3 (4 bytes with an embedded NUL) -> 200" 200

# 11d-7. Complete: mint the ticket, then POST it to assemble and commit.
http POST "/api/multipart/$MP_UID/complete" "{\"part_count\":3,\"total_size\":$MP_TOTAL,\"sha256\":\"$MP_SHA\"}"
expect_code "POST /api/multipart/$MP_UID/complete -> 200" 200
MPC_URL=$(url_field "$BODY" complete_url)
check "complete ticket is a POST" '"method":"POST"' "$BODY"
check "complete_url targets the node's /mp/<id>/complete" "$NODE1_BASE/mp/$MP_UID/complete?" "$MPC_URL"

abs_call POST "$MPC_URL"
expect_code "POST complete_url assembles 3 parts and commits -> 200" 200
check "complete commit reports the object key" '"key":"mp.bin"' "$BODY"
check "complete commit reports the assembled size" "\"size\":$MP_TOTAL" "$BODY"
check "complete commit reports the assembled sha256" "\"sha256\":\"$MP_SHA\"" "$BODY"
check "complete commit reports node-1" "\"node_id\":\"$NODE1_ID\"" "$BODY"

# replay of the spent complete ticket -> 410
abs_call POST "$MPC_URL"
expect_code "replay of the spent complete ticket -> 410" 410

# 11d-8. The gateway catalog now lists the assembled object.
http GET /api/buckets/fo/objects
expect_code "GET /api/buckets/fo/objects after multipart complete -> 200" 200
check "catalog lists the multipart object" '"key":"mp.bin"' "$BODY"
check "catalog records the multipart sha256" "\"sha256\":\"$MP_SHA\"" "$BODY"

# 11d-9. Download the object: byte-exact concatenation of the 3 parts.
http GET /api/objects/fo/mp.bin
expect_code "GET /api/objects/fo/mp.bin ticket -> 200" 200
MP_DL=$(url_field "$BODY" download_url)
dl_get "$MP_DL"
expect_code "GET multipart download_url -> 200" 200
if cmp -s "$TMP_BODY" "$MP_CAT"; then
  ok "multipart download is byte-exact (3 parts, embedded NULs survive)"
else
  bad "multipart download bytes differ from part1||part2||part3"
fi
DL_SHA=$(shasum -a 256 "$TMP_BODY" | cut -d' ' -f1)
check "multipart download sha256 matches the assembled payload" "$MP_SHA" "$DL_SHA"

# 11d-10. The node purged every staged part after the complete.
MP_DIR1="$LOCAL_ROOT1/.multipart/$MP_UID"
if [ -d "$MP_DIR1" ]; then
  MP_LEFT=$(ls -A "$MP_DIR1" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$MP_LEFT" = "0" ]; then
    ok "staged parts purged after complete (0 files remain)"
  else
    bad "staged parts remain after complete ($MP_LEFT files)"
  fi
else
  bad "multipart session staging dir missing at $MP_DIR1"
fi

# 11d-11. Abort flow: create a session, stage one part, abort it, and prove
# the staged part is purged and a later complete is refused.
http POST /api/multipart "{\"bucket\":\"fo\",\"key\":\"mp-abort.bin\",\"expected_size\":$MP1_LEN}"
expect_code "POST /api/multipart (abort session) -> 201" 201
MPA_UID=$(url_field "$BODY" upload_id)
http POST "/api/multipart/$MPA_UID/parts" "{\"part_number\":1,\"size\":$MP1_LEN,\"sha256\":\"$MP1_SHA\"}"
expect_code "POST /api/multipart/$MPA_UID/parts (abort session) -> 200" 200
MPA_P1_URL=$(url_field "$BODY" upload_url)
put_file "$MPA_P1_URL" "$MP1"
expect_code "PUT abort-session part 1 -> 200" 200
if [ -f "$LOCAL_ROOT1/.multipart/$MPA_UID/part-1" ]; then
  ok "abort-session part 1 staged before the abort"
else
  bad "abort-session part 1 missing before the abort"
fi

http DELETE "/api/multipart/$MPA_UID"
expect_code "DELETE /api/multipart/$MPA_UID -> 200" 200
check "abort reports aborted:true" '"aborted":true' "$BODY"
check "abort ticket is a DELETE" '"method":"DELETE"' "$BODY"
MPA_URL=$(url_field "$BODY" abort_url)
check "abort_url targets the node's /mp/<id>" "$NODE1_BASE/mp/$MPA_UID?" "$MPA_URL"

abs_call DELETE "$MPA_URL"
expect_code "DELETE abort_url purges the staged part -> 200" 200
check "abort reports the staged part removed" '"parts_removed":1' "$BODY"
MPA_DIR="$LOCAL_ROOT1/.multipart/$MPA_UID"
if [ -d "$MPA_DIR" ]; then
  MPA_LEFT=$(ls -A "$MPA_DIR" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$MPA_LEFT" = "0" ]; then
    ok "staged parts purged after abort (0 files remain)"
  else
    bad "staged parts remain after abort ($MPA_LEFT files)"
  fi
else
  bad "abort session staging dir missing at $MPA_DIR"
fi

# A second abort replay is 410 (the abort ticket was spent).
abs_call DELETE "$MPA_URL"
expect_code "replay of the spent abort ticket -> 410" 410

# A complete on the aborted session is refused: the session is gone (404).
http POST "/api/multipart/$MPA_UID/complete" "{\"part_count\":1,\"total_size\":$MP1_LEN,\"sha256\":\"$MP1_SHA\"}"
expect_code "POST complete on an aborted session -> 404" 404

# ── 11e. v2.4 Live admin plane (ws::Hub /admin/v1/ws) + node CORS + console ──
# The mounted `ws::Hub` at `/admin/v1/ws` is the live feed the console's WS
# client subscribes to; the node's direct-to-node transfer surface must answer
# a browser CORS preflight; and the real `ui/` console must be served by the
# gateway's `DEPOT_UI_DIR=./ui` static fallback.

# 11e-1. The one live feed is the mounted `ws::Hub` at `/admin/v1/ws` (bound to
# `proto::AdminActivity` with `requires: [admin]`); the redundant
# `/admin/v1/events` SSE endpoint no longer exists. The activity ring the old
# SSE frame carried is now the declarative `GET /admin/v1/activity` row.
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/activity"
expect_code "GET /admin/v1/activity with operator token -> 200" 200
if body_has '"entries":['; then
  ok "admin activity row carries the AdminActivityResp entries ring"
else
  bad "admin activity row missing entries ring"
fi
admin_get "$BASE/admin/v1/events"
expect_code "GET /admin/v1/events removed (no SSE) -> 404" 404

# 11e-2. Node CORS preflight: the browser probes OPTIONS before a cross-origin
# PUT with Range/Authorization, and the node must answer 204 + allow headers.
CORS_HDR=$(mktemp /tmp/depot-smoke-cors.XXXXXX)
CORS_BODY=$(mktemp /tmp/depot-smoke-corsbody.XXXXXX)
CORS_CODE=$(curl -s -m 10 -X OPTIONS -D "$CORS_HDR" -o "$CORS_BODY" -w '%{http_code}' \
  "$NODE1_BASE/u/test" 2>/dev/null)
if [ "$CORS_CODE" = "204" ]; then
  ok "node OPTIONS /u/test preflight -> 204 No Content"
else
  bad "node OPTIONS /u/test preflight expected 204, got [$CORS_CODE]"
fi
if grep -qi 'access-control-allow-origin: \*' "$CORS_HDR" 2>/dev/null; then
  ok "node preflight answers Access-Control-Allow-Origin: *"
else
  bad "node preflight missing Access-Control-Allow-Origin: *"
fi
if grep -qi 'access-control-allow-methods:.*PUT' "$CORS_HDR" 2>/dev/null; then
  ok "node preflight advertises Access-Control-Allow-Methods incl. PUT"
else
  bad "node preflight missing Access-Control-Allow-Methods"
fi
if grep -qi 'access-control-allow-headers:.*Range' "$CORS_HDR" 2>/dev/null; then
  ok "node preflight advertises Access-Control-Allow-Headers incl. Range"
else
  bad "node preflight missing Access-Control-Allow-Headers"
fi
if [ ! -s "$CORS_BODY" ]; then
  ok "node preflight body is empty"
else
  bad "node preflight body should be empty"
fi
# A plain download answer must carry the allow-origin too, so a browser fetch
# of a presigned download URL can read the bytes and the ETag.
DL_CORS_HDR=$(mktemp /tmp/depot-smoke-dlcors.XXXXXX)
DL_CORS_URL=$(url_field "$(curl -s -m 10 "$BASE/api/objects/fo/fo.txt")" download_url)
curl -s -m 10 -D "$DL_CORS_HDR" -o /dev/null "$DL_CORS_URL" 2>/dev/null
if grep -qi 'access-control-allow-origin: \*' "$DL_CORS_HDR" 2>/dev/null; then
  ok "node download answer carries Access-Control-Allow-Origin: *"
else
  bad "node download answer missing Access-Control-Allow-Origin: *"
fi
rm -f "$CORS_HDR" "$CORS_BODY" "$DL_CORS_HDR"

# 11e-3. Live WS /admin/v1/ws on the RUNNING gateway (it already has the hub
# mounted at /admin/v1/ws): an unauthenticated or wrong-token subscriber is
# refused with kind unauthenticated, the operator token subscribes, and a live
# bucket create + object put on :8095 push frames over the open socket.
WS_PY=$(mktemp /tmp/depot-smoke-ws.XXXXXX)
cat > "$WS_PY" <<'PYWS'
import base64, json, os, socket, sys, threading, time, urllib.request

HOST = "127.0.0.1:8095"
TOPIC = "AdminActivity"
TOKEN = os.environ.get("WS_TOKEN", "")


def ws_frame(payload):
    b = payload.encode()
    h = b"\x81"
    n = len(b)
    if n < 126:
        h += bytes([n])
    else:
        h += bytes([126]) + n.to_bytes(2, "big")
    return h + b


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            break
        buf += chunk
    return buf


def read_frame(s):
    head = recv_exact(s, 2)
    if len(head) < 2:
        return None
    ln = head[1] & 0x7F
    if ln == 126:
        ln = int.from_bytes(recv_exact(s, 2), "big")
    elif ln == 127:
        ln = int.from_bytes(recv_exact(s, 8), "big")
    return recv_exact(s, ln).decode(errors="replace")


def handshake(token):
    s = socket.create_connection(tuple(HOST.split(":")), timeout=6)
    s.settimeout(6)
    key = base64.b64encode(os.urandom(16)).decode()
    path = "/admin/v1/ws" + (("?access_token=" + token) if token else "")
    req = ("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\n"
           "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
           "Sec-WebSocket-Version: 13\r\n\r\n") % (path, HOST, key)
    s.sendall(req.encode())
    head = s.recv(4096)
    return s, head.split(b"\r\n")[0].decode(errors="replace")


def subscribe(s):
    s.sendall(ws_frame(json.dumps({"type": "subscribe", "topic": TOPIC})))
    return read_frame(s) or ""


def http_json(path, payload):
    req = urllib.request.Request(
        "http://" + HOST + path,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    return urllib.request.urlopen(req, timeout=8).read()


results = []


def check(name, cond, detail=""):
    results.append((name, bool(cond), detail))


# (a) unauthenticated subscriber -> refusal kind unauthenticated.
s, line = handshake("")
check("WS handshake (no token) -> 101 Switching Protocols", "101" in line, line)
reply = subscribe(s)
try:
    j = json.loads(reply)
except Exception:
    j = {}
refused = j.get("type") == "refusal" and (j.get("refusal") or {}).get("kind") == "unauthenticated"
check("WS unauthenticated subscribe -> refusal unauthenticated", refused, reply[:200])
s.close()

# (b) wrong token -> refusal kind unauthenticated.
s, line = handshake("not-the-token")
reply = subscribe(s)
try:
    j = json.loads(reply)
except Exception:
    j = {}
refused = j.get("type") == "refusal" and (j.get("refusal") or {}).get("kind") == "unauthenticated"
check("WS wrong-token subscribe -> refusal unauthenticated", refused, reply[:200])
s.close()

# (c) operator token -> subscribed, then live mutations push frames.
s, line = handshake(TOKEN)
reply = subscribe(s)
try:
    j = json.loads(reply)
except Exception:
    j = {}
check("WS operator-token subscribe -> subscribed",
      j.get("type") == "subscribed" and j.get("topic") == TOPIC, reply[:200])

frames = []
stop = threading.Event()


def reader():
    while not stop.is_set():
        try:
            f = read_frame(s)
        except Exception:
            break
        if f is None:
            break
        frames.append(f)


t = threading.Thread(target=reader)
t.daemon = True
t.start()

# Live bucket create on the control plane.
try:
    http_json("/api/buckets", {"name": "ws-bucket", "max_bytes": 1048576})
    check("WS live bucket create on :8095 -> 201 path", True)
except Exception as e:
    check("WS live bucket create on :8095 -> 201 path", False, str(e))

# Live object put: mint an upload ticket, PUT the bytes at the node.
payload = b"ws-live-object"
import hashlib
sha = hashlib.sha256(payload).hexdigest()
ticket = json.loads(http_json("/api/uploads", {
    "bucket": "ws-bucket", "key": "live.txt", "size": len(payload),
    "sha256": sha, "content_type": "text/plain"}))
up = urllib.request.Request(ticket["upload_url"], data=payload, method="PUT",
                            headers={"Content-Type": "text/plain"})
urllib.request.urlopen(up, timeout=8).read()
check("WS live object put (ticket + direct node PUT)", True)

# Wait for frames to arrive over the open socket.
deadline = time.time() + 6
while time.time() < deadline:
    if len(frames) >= 2:
        break
    time.sleep(0.2)
stop.set()
s.close()

joined = "\n".join(frames)
check("WS pushed a bucket_created frame over the open socket",
      '"kind":"bucket_created"' in joined, joined[:300])
check("WS pushed a put frame over the open socket",
      '"kind":"put"' in joined, joined[:300])
check("WS frames are hub event frames carrying the AdminActivity topic",
      '"type":"event"' in joined and TOPIC in joined, joined[:200])

for name, good, detail in results:
    print(("OK " if good else "BAD ") + name + ("" if good else " || " + str(detail)[:200]))
sys.exit(0 if all(g for _, g, _ in results) else 1)
PYWS

if WS_TOKEN="$OP_TOKEN" python3 "$WS_PY" > /tmp/depot-smoke-wsout.$$ 2>&1; then
  while IFS= read -r wsline; do
    case "$wsline" in
      OK\ *) ok "${wsline#OK }" ;;
      *) : ;;
    esac
  done < /tmp/depot-smoke-wsout.$$
else
  while IFS= read -r wsline; do
    case "$wsline" in
      BAD\ *) bad "${wsline#BAD }" ;;
      OK\ *) ok "${wsline#OK }" ;;
      *) : ;;
    esac
  done < /tmp/depot-smoke-wsout.$$
  if [ ! -s /tmp/depot-smoke-wsout.$$ ]; then
    bad "WS probe produced no output"
  fi
fi
rm -f /tmp/depot-smoke-wsout.$$ "$WS_PY"

# 11e-4. Real console: restart the gateway with DEPOT_UI_DIR=./ui so the static
# fallback serves the checked-in console (index.html, the SPA route, the Hale
# UI Kit token stylesheet, the module app.js).
kill "$GW_PID" 2>/dev/null
wait "$GW_PID" 2>/dev/null
GW_PID=""
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null || break
  sleep 0.1
  i=$((i + 1))
done
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_CATALOG_FILE="$CAT_FILE" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_ID="$GW_NODE_ID" \
  DEPOT_NODE_URL="$GW_NODE_URL" \
  DEPOT_OPERATOR_TOKEN="$OP_TOKEN" \
  DEPOT_UI_DIR="./ui" \
  "$GW_BIN" >"$GW_LOG" 2>&1 &
GW_PID=$!
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  ok "console gateway booted with DEPOT_UI_DIR=./ui"
else
  bad "console gateway did not boot with DEPOT_UI_DIR=./ui"
  cat "$GW_LOG"
fi

# The status endpoint must report the UI is enabled.
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/status"
expect_code "GET /admin/v1/status with console gateway -> 200" 200
if body_has '"ui_enabled":true'; then
  ok "console gateway reports ui_enabled:true for DEPOT_UI_DIR=./ui"
else
  bad "console gateway does not report ui_enabled:true"
fi

admin_get "$BASE/"
expect_code "GET / (console index.html) -> 200" 200
if hdr_has 'text/html'; then
  ok "GET / console served as text/html"
else
  bad "GET / console not text/html"
fi
if body_has 'data-theme="carbon"'; then
  ok "GET / console shell defaults to the carbon theme"
else
  bad "GET / console shell missing data-theme=carbon"
fi
if body_has '/styles.css'; then
  ok "GET / console shell links /styles.css"
else
  bad "GET / console shell missing /styles.css link"
fi
if body_has 'src="/app.js"'; then
  ok "GET / console shell loads the /app.js module"
else
  bad "GET / console shell missing /app.js module"
fi
# Strict CSP posture: exactly one <script> tag and it carries src= (no inline).
SCRIPT_TAGS=$(grep -c '<script' "$TMP_BODY" 2>/dev/null | tr -d ' ')
INLINE_SCRIPTS=$(grep -c '<script>' "$TMP_BODY" 2>/dev/null | tr -d ' ')
if [ "${SCRIPT_TAGS:-0}" = "1" ] && [ "${INLINE_SCRIPTS:-0}" = "0" ]; then
  ok "ui/index.html has exactly one <script> tag and zero inline scripts"
else
  bad "ui/index.html script tags=$SCRIPT_TAGS inline=$INLINE_SCRIPTS (expected 1/0)"
fi
# An inline handler attribute is `on<event>="…"` in the tag itself: match it
# after whitespace (an `onclick=`, never a `content=` substring).
if grep -qE '[[:space:]]on(click|change|input|submit|load|error|focus|blur|keydown|keyup|keypress|mouseover|mouseout|change)="' "$TMP_BODY" 2>/dev/null; then
  bad "ui/index.html has an inline event handler attribute"
else
  ok "ui/index.html has zero inline event handler attributes"
fi

# SPA route: an extension-less path falls back to the console shell.
admin_get "$BASE/buckets"
expect_code "GET /buckets (console SPA route) -> 200" 200
if hdr_has 'text/html'; then
  ok "GET /buckets SPA route served as text/html"
else
  bad "GET /buckets SPA route not text/html"
fi
if body_has 'data-theme="carbon"'; then
  ok "GET /buckets falls back to the console shell"
else
  bad "GET /buckets did not return the console shell"
fi

admin_get "$BASE/styles.css"
expect_code "GET /styles.css -> 200" 200
if hdr_has 'text/css'; then
  ok "GET /styles.css served as text/css"
else
  bad "GET /styles.css not text/css"
fi
if body_has '--color-bg-0: #0D0D11'; then
  ok "GET /styles.css carries the carbon token set (Hale UI Kit)"
else
  bad "GET /styles.css missing the carbon token block"
fi
if body_has ':root[data-theme="ledger"]'; then
  ok "GET /styles.css carries all seven theme blocks"
else
  bad "GET /styles.css missing a theme block"
fi

admin_get "$BASE/app.js"
expect_code "GET /app.js -> 200" 200
if hdr_has 'javascript'; then
  ok "GET /app.js served as javascript"
else
  bad "GET /app.js not javascript"
fi
if body_has "'AdminActivity'"; then
  ok "GET /app.js subscribes the hub's clean AdminActivity topic"
else
  bad "GET /app.js missing the ws subscribe topic string"
fi
if body_has '/admin/v1/ws'; then
  ok "GET /app.js connects to /admin/v1/ws for the live feed"
else
  bad "GET /app.js missing the /admin/v1/ws path"
fi

# ── 11f. v2.5 Depot §3: CLI flags, startup logging, graceful shutdown, packaging ──
# DIRECTION.md §3 (Operational & Habitat Polish): --help, flag-over-env config,
# one non-secret startup log line, SIGTERM graceful teardown, plus the
# shipping install.sh and docker-compose.yml artifacts.

# 11f-1. --help / -h exits 0 and documents every flag the binary accepts.
CLI_OUT=$(mktemp /tmp/depot-smoke-cliout.XXXXXX)
"$GW_BIN" --help >"$CLI_OUT" 2>&1
CLI_RC=$?
check "gateway --help exits 0" "0" "$CLI_RC"
CLI_TEXT=$(cat "$CLI_OUT")
for f in "-h, --help" "--bind" "--nats" "--catalog" "--ui" "--node-id" "--node-url"; do
  check "gateway --help documents $f" "$f" "$CLI_TEXT"
done
# DNA secret confinement: the operator bearer token has NO CLI flag — it is
# named by env/vault and resolved @sealed, so it never enters argv or a String.
case "$CLI_TEXT" in
  *"--operator-token"*)
    bad "gateway --help must NOT document --operator-token (secret confinement)" ;;
  *)
    ok "gateway --help lists no --operator-token flag (secret confinement)" ;;
esac
check "gateway --help names the DEPOT_OPERATOR_TOKEN env source" "DEPOT_OPERATOR_TOKEN" "$CLI_TEXT"
check "gateway --help names the HALE_SECRET_OPERATOR_TOKEN vault slot" "HALE_SECRET_OPERATOR_TOKEN" "$CLI_TEXT"

"$NODE_BIN" --help >"$CLI_OUT" 2>&1
CLI_RC=$?
check "node --help exits 0" "0" "$CLI_RC"
CLI_TEXT=$(cat "$CLI_OUT")
for f in "-h, --help" "--port" "--nats" "--node-id" "--public-url" "--gateway-url" "--local-root" "--mount-dir" "--capacity-bytes"; do
  check "node --help documents $f" "$f" "$CLI_TEXT"
done

"$GW_BIN" -h >/dev/null 2>&1
CLI_RC=$?
check "gateway -h exits 0" "0" "$CLI_RC"
"$NODE_BIN" -h >/dev/null 2>&1
CLI_RC=$?
check "node -h exits 0" "0" "$CLI_RC"

# 11f-2. Boot a standalone gateway and node STRICTLY through CLI flags on
# scratch ports, with conflicting DEPOT_* env vars set: the flags must win,
# `--nats ""` must disable NATS, and the startup line must carry no secret.
CLI_GW_BIND="127.0.0.1:18095"
CLI_GW_BASE="http://$CLI_GW_BIND"
CLI_NODE_BIND="127.0.0.1:18096"
CLI_NODE_BASE="http://$CLI_NODE_BIND"
for bp in "$CLI_GW_BIND" "$CLI_NODE_BIND"; do
  if curl -s -m 1 -o /dev/null "http://$bp/healthz" 2>/dev/null; then
    printf 'FATAL: something is already listening on %s\n' "$bp"
    exit 2
  fi
done
CLI_LOG_GW=$(mktemp /tmp/depot-smoke-cli-gw.XXXXXX)
CLI_LOG_NODE=$(mktemp /tmp/depot-smoke-cli-node.XXXXXX)
CLI_CAT=$(mktemp /tmp/depot-smoke-cli-catalog.XXXXXX)
rm -f "$CLI_CAT"
CLI_LOCAL=$(mktemp -d /tmp/depot-smoke-cli-local.XXXXXX)
CLI_MOUNT=$(mktemp -d /tmp/depot-smoke-cli-mount.XXXXXX)
touch "$CLI_MOUNT/.depot-mounted"

DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_BIND="127.0.0.1:19995" \
  DEPOT_NATS_URL="nats://127.0.0.1:1" \
  DEPOT_CATALOG_FILE="/tmp/depot-conflict-catalog.json" \
  DEPOT_UI_DIR="/depot-conflict-ui" \
  DEPOT_NODE_ID="env-node" \
  DEPOT_OPERATOR_TOKEN="" \
  "$GW_BIN" "--bind=$CLI_GW_BIND" --nats "" --catalog "$CLI_CAT" --ui ./ui \
  >"$CLI_LOG_GW" 2>&1 &
CLI_GW_PID=$!

DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_NODE_PORT=19996 \
  DEPOT_NODE_ID="env-node" \
  DEPOT_NATS_URL="nats://127.0.0.1:1" \
  DEPOT_NODE_PUBLIC_URL="http://127.0.0.1:19996" \
  DEPOT_GATEWAY_URL="http://127.0.0.1:19995" \
  DEPOT_LOCAL_ROOT="/tmp/depot-conflict-local" \
  DEPOT_MOUNT_DIR="/tmp/depot-conflict-mnt" \
  DEPOT_NODE_CAPACITY_BYTES=1 \
  "$NODE_BIN" --port 18096 --node-id cli-node --public-url "$CLI_NODE_BASE" \
    --gateway-url "$CLI_GW_BASE" --local-root "$CLI_LOCAL" \
    --mount-dir "$CLI_MOUNT" --capacity-bytes 65536 --nats "" \
  >"$CLI_LOG_NODE" 2>&1 &
CLI_NODE_PID=$!

cli_gw_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$CLI_GW_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}
cli_node_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$CLI_NODE_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$CLI_GW_BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$CLI_GW_BASE/healthz" 2>/dev/null; then
  ok "CLI-flag gateway serving on $CLI_GW_BIND"
else
  bad "CLI-flag gateway never became healthy on $CLI_GW_BIND"
  cat "$CLI_LOG_GW"
fi
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$CLI_NODE_BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$CLI_NODE_BASE/healthz" 2>/dev/null; then
  ok "CLI-flag node serving on $CLI_NODE_BIND"
else
  bad "CLI-flag node never became healthy on $CLI_NODE_BIND"
  cat "$CLI_LOG_NODE"
fi

# 11f-3. The startup line carries the resolved non-secret configuration and no
# secret ever appears in the log.
CLI_GW_LOG=$(cat "$CLI_LOG_GW")
check "CLI gateway startup logs the flag bind" "bind=127.0.0.1:18095" "$CLI_GW_LOG"
check "CLI gateway startup logs --nats empty (NATS disabled)" "nats= catalog=" "$CLI_GW_LOG"
check "CLI gateway startup logs the flag catalog" "catalog=$CLI_CAT" "$CLI_GW_LOG"
check "CLI gateway startup logs ui_enabled" "ui_enabled=true" "$CLI_GW_LOG"
check "CLI gateway startup logs auth_required=false" "auth_required=false" "$CLI_GW_LOG"
case "$CLI_GW_LOG" in
  *"$SECRET"*) bad "gateway startup log leaked the ticket secret" ;;
  *) ok "gateway startup log omits the ticket secret" ;;
esac
case "$CLI_GW_LOG" in
  *"$OP_TOKEN"*) bad "gateway startup log leaked the operator token" ;;
  *) ok "gateway startup log omits the operator token" ;;
esac

CLI_NODE_LOG=$(cat "$CLI_LOG_NODE")
check "CLI node startup logs the flag port" "port=18096" "$CLI_NODE_LOG"
check "CLI node startup logs the flag node-id" "node_id=cli-node" "$CLI_NODE_LOG"
check "CLI node startup logs --nats empty" "nats= public_url=" "$CLI_NODE_LOG"
check "CLI node startup logs the flag capacity" "capacity_bytes=65536" "$CLI_NODE_LOG"
case "$CLI_NODE_LOG" in
  *"$SECRET"*) bad "node startup log leaked the ticket secret" ;;
  *) ok "node startup log omits the ticket secret" ;;
esac

# 11f-4. Both servers answer on the CLI-flag ports with the CLI-flag values.
cli_gw_http GET /healthz
expect_code "CLI gateway GET /healthz -> 200" 200
check "CLI gateway healthz ok" '"ok":true' "$BODY"
check "CLI gateway healthz service" '"service":"depot"' "$BODY"

cli_node_http GET /node/stats
expect_code "CLI node GET /node/stats -> 200" 200
check "CLI node stats node_id (flag --node-id)" '"node_id":"cli-node"' "$BODY"
check "CLI node stats capacity 65536 (flag --capacity-bytes)" '"capacity_bytes":65536' "$BODY"
check "CLI node stats local_ok (flag --local-root)" '"local_ok":true' "$BODY"
check "CLI node stats mount_ok (flag --mount-dir + sentinel)" '"mount_ok":true' "$BODY"

# 11f-5. SIGTERM tears both binaries down cleanly within 5s and logs shutdown.
kill -TERM "$CLI_GW_PID" 2>/dev/null
kill -TERM "$CLI_NODE_PID" 2>/dev/null
CLI_T0=$(date +%s)
( sleep 5; kill -9 "$CLI_GW_PID" 2>/dev/null; kill -9 "$CLI_NODE_PID" 2>/dev/null ) &
CLI_GUARD=$!
wait "$CLI_GW_PID" 2>/dev/null
CLI_GW_RC=$?
wait "$CLI_NODE_PID" 2>/dev/null
CLI_NODE_RC=$?
CLI_T1=$(date +%s)
kill "$CLI_GUARD" 2>/dev/null
wait "$CLI_GUARD" 2>/dev/null
CLI_GW_PID=""
CLI_NODE_PID=""

check "SIGTERM: CLI gateway exited 0 (graceful)" "0" "$CLI_GW_RC"
check "SIGTERM: CLI node exited 0 (graceful)" "0" "$CLI_NODE_RC"
CLI_STOP_ELAPSED=$((CLI_T1 - CLI_T0))
if [ "$CLI_STOP_ELAPSED" -le 5 ]; then
  ok "SIGTERM: both binaries exited within ${CLI_STOP_ELAPSED}s (<= 5s)"
else
  bad "SIGTERM: teardown took ${CLI_STOP_ELAPSED}s (expected <= 5s)"
fi

CLI_GW_LOG=$(cat "$CLI_LOG_GW")
check "gateway shutdown logged" 'shutdown complete' "$CLI_GW_LOG"
CLI_NODE_LOG=$(cat "$CLI_LOG_NODE")
check "node shutdown logged" 'shutdown complete' "$CLI_NODE_LOG"
if curl -s -m 1 -o /dev/null "$CLI_GW_BASE/healthz" 2>/dev/null; then
  bad "CLI gateway still answering after SIGTERM"
else
  ok "CLI gateway stopped listening after SIGTERM"
fi
if curl -s -m 1 -o /dev/null "$CLI_NODE_BASE/healthz" 2>/dev/null; then
  bad "CLI node still answering after SIGTERM"
else
  ok "CLI node stopped listening after SIGTERM"
fi

# 11f-6. Shipping artifacts: install.sh syntax + --plan dry-run, compose config.
sh -n apps/node/install.sh >/dev/null 2>&1
CLI_RC=$?
check "sh -n apps/node/install.sh -> 0" "0" "$CLI_RC"

CLI_HOME=$(mktemp -d /tmp/depot-smoke-home.XXXXXX)
CLI_PLAN=$(mktemp /tmp/depot-smoke-plan.XXXXXX)
HOME="$CLI_HOME" sh apps/node/install.sh install --id smoke-1 --gateway http://127.0.0.1:8095 --plan >"$CLI_PLAN" 2>&1
CLI_RC=$?
check "install.sh install --id smoke-1 --gateway http://127.0.0.1:8095 --plan exits 0" "0" "$CLI_RC"
CLI_PLAN_TEXT=$(cat "$CLI_PLAN")
check "install.sh --plan resolves the node home under HOME" "home=$CLI_HOME/.depot/nodes/smoke-1" "$CLI_PLAN_TEXT"
check "install.sh --plan prints the directory actions" "plan: mkdir -p" "$CLI_PLAN_TEXT"
check "install.sh --plan prints the binary install" "plan: install -m 0755" "$CLI_PLAN_TEXT"
check "install.sh --plan prints the 0600 env write" "plan: write $CLI_HOME/.depot/nodes/smoke-1/depot-node.env (0600)" "$CLI_PLAN_TEXT"
check "install.sh --plan wires the gateway URL" "DEPOT_GATEWAY_URL='http://127.0.0.1:8095'" "$CLI_PLAN_TEXT"
if [ ! -d "$CLI_HOME/.depot" ]; then
  ok "install.sh --plan created nothing on the host (dry-run)"
else
  bad "install.sh --plan mutated the host"
fi

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  docker compose -f docker-compose.yml config -q >/dev/null 2>&1
  CLI_RC=$?
  check "docker compose -f docker-compose.yml config -q -> 0" "0" "$CLI_RC"
else
  ok "docker compose unavailable — docker-compose.yml config validation skipped"
fi

# 11f-7. Release the scratch files from this section.
rm -rf "$CLI_OUT" "$CLI_LOG_GW" "$CLI_LOG_NODE" "$CLI_CAT" "$CLI_LOCAL" "$CLI_MOUNT" "$CLI_HOME" "$CLI_PLAN"
CLI_OUT=""
CLI_LOG_GW=""
CLI_LOG_NODE=""
CLI_CAT=""
CLI_LOCAL=""
CLI_MOUNT=""
CLI_HOME=""
CLI_PLAN=""

# ── 11g. DNA Architectural Engineering Standard gates ───────────────────────
# Committed spec/ contracts, zero bare @unbounded, and a live Habitat local-vault
# bearer run (secret confinement: the operator token is named, never in argv).

# 11g-1. The committed contract bundle exists and is current (drift gate): the
# exported DepotApi surface must match spec/ byte-for-byte.
for sf in DepotApi.description.json DepotApi.openapi.json DepotApi.json-schema.json DepotApi.mcp.json DepotApi.proto DIGEST; do
  if [ -f "spec/$sf" ]; then
    ok "committed spec contract present: spec/$sf"
  else
    bad "committed spec contract missing: spec/$sf"
  fi
done
if command -v hale >/dev/null 2>&1; then
  DNA_OUT=$(mktemp /tmp/depot-smoke-dna-export.XXXXXX)
  hale api export --surface DepotApi --check spec ./apps/gateway >"$DNA_OUT" 2>&1
  DNA_RC=$?
  check "spec/ drift gate: hale api export --surface DepotApi --check spec ./apps/gateway -> 0" "0" "$DNA_RC"
  if [ "$DNA_RC" -eq 0 ]; then
    ok "committed spec/ bundle is current (no drift from apps/gateway)"
  else
    bad "spec/ drifted from the DepotApi surface: $(cat "$DNA_OUT")"
  fi
else
  ok "hale unavailable — spec/ drift gate skipped"
fi

# 11g-2. Zero bare @unbounded across apps/, lib/, proto/, policy/ and fleet/.
# @unbounded survives ONLY with a `// GH #<issue>` comment; there are none left.
UNBOUNDED_HITS=$(grep -rn "@unbounded" apps lib proto policy fleet --include='*.hl' 2>/dev/null)
if [ -z "$UNBOUNDED_HITS" ]; then
  ok "zero bare @unbounded across apps/ lib/ proto/ policy/ fleet/ (DNA memory bounds)"
else
  bad "bare @unbounded remains: $UNBOUNDED_HITS"
fi

# 11g-3. Live Habitat local-vault bearer: boot the gateway with DEPOT_OPERATOR_TOKEN
# UNSET plus a temp HALE_VAULT_DIR holding the operator token in the vault slot
# named by HALE_SECRET_OPERATOR_TOKEN. The @sealed gate must resolve that slot:
# 403 with no bearer (the anonymous `public` principal holds no `admin` role),
# 200 auth_required:true with the vault bearer, 401 wrong (OperatorBearer
# refuses the bearer itself).
VAULT_GW_BIND="127.0.0.1:18097"
VAULT_GW_BASE="http://$VAULT_GW_BIND"
VAULT_SLOT="operator-token"
VAULT_BEARER="vault-operator-token-9f3a7c"
if curl -s -m 1 -o /dev/null "$VAULT_GW_BASE/healthz" 2>/dev/null; then
  printf 'FATAL: something is already listening on %s\n' "$VAULT_GW_BIND"
  exit 2
fi
VAULT_DIR=$(mktemp -d /tmp/depot-smoke-vault.XXXXXX)
# The vault slot is the FILE named $VAULT_SLOT; its CONTENT is the bearer.
printf '%s' "$VAULT_BEARER" > "$VAULT_DIR/$VAULT_SLOT"
VAULT_LOG=$(mktemp /tmp/depot-smoke-vault-gw.XXXXXX)
VAULT_CAT=$(mktemp /tmp/depot-smoke-vault-catalog.XXXXXX)
rm -f "$VAULT_CAT"

env -u DEPOT_OPERATOR_TOKEN \
  DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_BIND="$VAULT_GW_BIND" \
  DEPOT_NATS_URL="" \
  DEPOT_CATALOG_FILE="$VAULT_CAT" \
  DEPOT_UI_DIR="" \
  HALE_VAULT_DIR="$VAULT_DIR" \
  HALE_SECRET_OPERATOR_TOKEN="$VAULT_SLOT" \
  "$GW_BIN" >"$VAULT_LOG" 2>&1 &
VAULT_GW_PID=$!

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$VAULT_GW_BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$VAULT_GW_BASE/healthz" 2>/dev/null; then
  ok "Habitat local-vault gateway serving on $VAULT_GW_BIND"
else
  bad "Habitat local-vault gateway never became healthy on $VAULT_GW_BIND"
  cat "$VAULT_LOG"
fi

vault_gw_http() {
  VAULT_METHOD="$1"
  VAULT_PATH="$2"
  shift 2
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$VAULT_METHOD" "$VAULT_GW_BASE$VAULT_PATH" "$@" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

vault_gw_http GET /admin/v1/status
expect_code "vault gateway: GET /admin/v1/status without bearer -> 403" 403

vault_gw_http GET /admin/v1/status -H "Authorization: Bearer $VAULT_BEARER"
expect_code "vault gateway: GET /admin/v1/status with the vault bearer -> 200" 200
check "vault gateway: auth_required=true resolved from the vault slot" '"auth_required":true' "$BODY"

vault_gw_http GET /admin/v1/status -H "Authorization: Bearer wrong-vault-token"
expect_code "vault gateway: GET /admin/v1/status with a wrong bearer -> 401" 401

VAULT_LOG_TEXT=$(cat "$VAULT_LOG")
check "vault gateway startup logs auth_required=true" "auth_required=true" "$VAULT_LOG_TEXT"
case "$VAULT_LOG_TEXT" in
  *"$VAULT_BEARER"*) bad "vault gateway startup log leaked the operator token" ;;
  *) ok "vault gateway startup log omits the operator token" ;;
esac

kill -TERM "$VAULT_GW_PID" 2>/dev/null
wait "$VAULT_GW_PID" 2>/dev/null
VAULT_GW_PID=""
VAULT_LOG_TEXT=""

# Release the 11g scratch files.
rm -rf "${VAULT_DIR:-}" "${VAULT_LOG:-}" "${VAULT_CAT:-}" "${DNA_OUT:-}"
VAULT_DIR=""
VAULT_LOG=""
VAULT_CAT=""
DNA_OUT=""

# ── 11h. Admin-Configured Payload Routing (routing-v1) ───────────────────────
# Decouples clients from storage planes: admins configure priority-ordered rules
# on `/admin/v1/routes*` (`requires: [admin]`) + dry-run `POST /admin/v1/routes/explain`;
# clients supply semantic metadata (`bucket`, `key`, `size`, `content_type`, optional
# `payload_kind`). Changing or deleting a rule immediately cuts over new single-shot
# and multipart uploads while previously committed objects keep downloading from
# their recorded `(backend, node_id, node_url)`.

# Helper for authenticated admin requests with method + optional JSON body.
admin_http() {
  AH_METHOD="$1"
  AH_PATH="$2"
  shift 2
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$AH_METHOD" "$BASE$AH_PATH" "$@" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

# 11h-1. Committed spec/ bundle carries all 6 `/admin/v1/routes*` paths + `admin` role.
for rp in '"/admin/v1/routes"' '"/admin/v1/routes/{id}"' '"/admin/v1/routes/explain"'; do
  if grep -q "$rp" ./spec/DepotApi.openapi.json 2>/dev/null; then
    ok "spec/DepotApi.openapi.json exports $rp"
  else
    bad "spec/DepotApi.openapi.json missing $rp"
  fi
done
admin_get "$BASE/routes"
expect_code "GET /routes (console Routing SPA route) -> 200" 200
if hdr_has 'text/html' && body_has 'data-route="/routes"'; then
  ok "GET /routes serves console shell with Routing rail link"
else
  bad "GET /routes did not serve console shell with Routing rail link"
fi

# 11h-2. Restart node-2 (:8097, local + mount MOUNTED, 1MiB cap) so both nodes
# are live alongside GW_PID (:8095 with OP_TOKEN and DEPOT_UI_DIR=./ui).
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_NATS_URL="$DEPOT_NATS_URL" \
  DEPOT_NODE_ID="$NODE2_ID" \
  DEPOT_NODE_PORT=8097 \
  DEPOT_NODE_PUBLIC_URL="$NODE2_BASE" \
  DEPOT_NODE_CAPACITY_BYTES=1048576 \
  DEPOT_GATEWAY_URL="$BASE" \
  DEPOT_LOCAL_ROOT="$LOCAL_ROOT2" \
  DEPOT_MOUNT_DIR="$MOUNT_DIR2" \
  "$NODE_BIN" >>"$NODE2_LOG" 2>&1 &
NODE2_PID=$!
i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$NODE2_BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$NODE2_BASE/healthz" 2>/dev/null; then
  ok "routing-v1: node-2 restarted on $NODE2_BIND (local + mount ready)"
else
  bad "routing-v1: node-2 failed to restart on $NODE2_BIND"
fi

# 11h-3. Declarative `requires: [admin]` enforcement on `/admin/v1/routes*`.
admin_http GET /admin/v1/routes
expect_code "GET /admin/v1/routes anonymous -> 403" 403
admin_http POST /admin/v1/routes -H 'content-type: application/json' \
  -d '{"id":"anon-try","backend":"local","storage_class":"hot"}'
expect_code "POST /admin/v1/routes anonymous -> 403" 403
admin_http POST /admin/v1/routes/explain -H 'content-type: application/json' \
  -d '{"bucket":"routed-demo","key":"a.txt","size":10}'
expect_code "POST /admin/v1/routes/explain anonymous -> 403" 403
admin_http GET /admin/v1/routes -H "Authorization: Bearer wrong-token"
expect_code "GET /admin/v1/routes wrong bearer -> 401" 401
admin_http GET /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/routes with operator bearer -> 200" 200
check "initial route table is empty" '"total":0' "$BODY"

# 11h-4. CRUD + validation + priority ordering.
admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"bad-range","min_size":2048,"max_size":1024,"backend":"mount","storage_class":"cold"}'
expect_code "POST /admin/v1/routes min_size > max_size -> 422 Invalid" 422

admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"explain","backend":"mount","storage_class":"cold"}'
expect_code "POST /admin/v1/routes reserved id 'explain' -> 422 Invalid" 422

admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"rule-z","name":"Temp warm","priority":5,"payload_kind":"temp","backend":"local","storage_class":"warm"}'
expect_code "POST /admin/v1/routes create rule-z -> 201" 201

admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"rule-a","name":"Backups to mount","priority":2,"bucket":"routed-demo","payload_kind":"backup","backend":"mount","storage_class":"cold"}'
expect_code "POST /admin/v1/routes create rule-a -> 201" 201

admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"rule-b","name":"Edge pin node-1","priority":2,"bucket":"routed-demo","key_prefix":"edge-","backend":"local","storage_class":"hot","preferred_node":"node-1"}'
expect_code "POST /admin/v1/routes create rule-b -> 201" 201

admin_http POST /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"rule-a","backend":"local","storage_class":"hot"}'
expect_code "POST /admin/v1/routes duplicate id -> 409 Conflict" 409

admin_http GET /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/routes -> 200" 200
check "list routes total is 3" '"total":3' "$BODY"
ROUTE_ORDER=$(printf '%s' "$BODY" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(",".join(r["id"] for r in d["rules"]))')
check "list routes sorted by priority asc then id asc" "rule-a,rule-b,rule-z" "$ROUTE_ORDER"

admin_http GET /admin/v1/routes/rule-a -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/routes/rule-a -> 200" 200
check "GET rule-a returns backend mount" '"backend":"mount"' "$BODY"

admin_http GET /admin/v1/routes/does-not-exist -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/routes/does-not-exist -> 404" 404

admin_http GET /admin/v1/status -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/status with 3 rules -> 200" 200
check "admin status reports routing_rules:3" '"routing_rules":3' "$BODY"

admin_get "$BASE/metrics"
expect_code "GET /metrics with routing rules -> 200" 200
if body_has 'depot_routing_rules'; then
  ok "GET /metrics exports depot_routing_rules"
else
  bad "GET /metrics missing depot_routing_rules"
fi

admin_http PATCH /admin/v1/routes/rule-z -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"id":"rule-z","enabled":false}'
expect_code "PATCH /admin/v1/routes/rule-z disable -> 200" 200
check "patched rule-z reports enabled:false" '"enabled":false' "$BODY"

# 11h-5. Create bucket `routed-demo` (defaults to local/hot) and verify explain dry-run.
http POST /api/buckets '{"name":"routed-demo","storage_class":"hot","backend":"local","max_bytes":1048576}'
expect_code "POST /api/buckets routed-demo (default local/hot) -> 201" 201

admin_http POST /admin/v1/routes/explain -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"bucket":"routed-demo","key":"nightly.bak","size":64,"content_type":"application/octet-stream","payload_kind":"backup"}'
expect_code "POST /admin/v1/routes/explain backup -> 200" 200
check "explain backup matched rule-a" '"rule_id":"rule-a"' "$BODY"
check "explain backup routes to mount" '"backend":"mount"' "$BODY"
check "explain backup routes to cold" '"storage_class":"cold"' "$BODY"

# Priority tie-break: both rule-a and rule-b have priority 2; rule-a < rule-b lexicographically.
admin_http POST /admin/v1/routes/explain -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"bucket":"routed-demo","key":"edge-tie.bak","size":16,"content_type":"application/octet-stream","payload_kind":"backup"}'
expect_code "POST /admin/v1/routes/explain priority tie-break -> 200" 200
check "explain priority tie-break picks rule-a over rule-b" '"rule_id":"rule-a"' "$BODY"

# Edge key without payload_kind matches rule-b and surfaces preferred_node=node-1.
admin_http POST /admin/v1/routes/explain -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"bucket":"routed-demo","key":"edge-pin.txt","size":16,"content_type":"text/plain"}'
expect_code "POST /admin/v1/routes/explain edge prefix -> 200" 200
check "explain edge prefix matched rule-b" '"rule_id":"rule-b"' "$BODY"
check "explain edge prefix pins preferred_node node-1" '"preferred_node":"node-1"' "$BODY"

# Disabled rule-z is skipped -> falls back to bucket default.
admin_http POST /admin/v1/routes/explain -H "Authorization: Bearer $OP_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"bucket":"routed-demo","key":"scratch.tmp","size":16,"content_type":"text/plain","payload_kind":"temp"}'
expect_code "POST /admin/v1/routes/explain disabled rule -> 200" 200
check "explain disabled rule falls back (matched:false)" '"matched":false' "$BODY"
check "explain disabled rule reason is bucket default" '"reason":"bucket default"' "$BODY"
check "explain disabled rule keeps bucket backend local" '"backend":"local"' "$BODY"

# 11h-6. Live decoupled uploads + preferred_node pinning + multipart + cutover.
# Object A: no matching rule -> lands on bucket default (`local`).
RT_A_BODY="plain-local-object-a"
RT_A_LEN=$(printf '%s' "$RT_A_BODY" | wc -c | tr -d ' ')
RT_A_SHA=$(sha_of "$RT_A_BODY")
http POST /api/uploads "{\"bucket\":\"routed-demo\",\"key\":\"plain.txt\",\"size\":$RT_A_LEN,\"sha256\":\"$RT_A_SHA\",\"content_type\":\"text/plain\"}"
expect_code "routed-demo upload A (bucket default) -> 201" 201
check "upload A uses local backend" '"backend":"local"' "$BODY"
check "upload A matched_rule_id is empty" '"matched_rule_id":""' "$BODY"
RT_A_URL=$(url_field "$BODY" upload_url)
put_raw "$RT_A_URL" "$RT_A_BODY"
expect_code "PUT upload A -> 200" 200

# Object B: client sends ONLY semantic payload_kind="backup" (never names mount!)
# -> rule-a routes to mount/cold -> auction picks node-2 (only mounted node).
RT_B_BODY="backup-payload-routed-to-mount-on-node-2"
RT_B_LEN=$(printf '%s' "$RT_B_BODY" | wc -c | tr -d ' ')
RT_B_SHA=$(sha_of "$RT_B_BODY")
http POST /api/uploads "{\"bucket\":\"routed-demo\",\"key\":\"nightly.bak\",\"size\":$RT_B_LEN,\"sha256\":\"$RT_B_SHA\",\"content_type\":\"application/octet-stream\",\"payload_kind\":\"backup\"}"
expect_code "routed-demo upload B (payload_kind=backup) -> 201" 201
check "upload B routed to mount backend" '"backend":"mount"' "$BODY"
check "upload B routed to cold storage_class" '"storage_class":"cold"' "$BODY"
check "upload B reports matched_rule_id rule-a" '"matched_rule_id":"rule-a"' "$BODY"
check "upload B placed on node-2 (mounted)" "\"node_id\":\"$NODE2_ID\"" "$BODY"
RT_B_URL=$(url_field "$BODY" upload_url)
put_raw "$RT_B_URL" "$RT_B_BODY"
expect_code "PUT upload B to mount on node-2 -> 200" 200
if [ -f "$MOUNT_DIR2/routed-demo/nightly.bak" ]; then
  ok "upload B physically stored on node-2 mount ($MOUNT_DIR2/routed-demo/nightly.bak)"
else
  bad "upload B missing from node-2 mount at $MOUNT_DIR2/routed-demo/nightly.bak"
fi
http GET /api/objects/routed-demo/nightly.bak
expect_code "GET metadata for upload B -> 200" 200
check "upload B ObjectMeta records payload_kind backup" '"payload_kind":"backup"' "$BODY"
check "upload B ObjectMeta records routed_by rule-a" '"routed_by":"rule-a"' "$BODY"

# Object C: key_prefix="edge-" -> rule-b pins preferred_node="node-1" (even though
# node-2 has 1MiB headroom vs node-1's 1KiB!).
RT_C_BODY="edge-pin-node1"
RT_C_LEN=$(printf '%s' "$RT_C_BODY" | wc -c | tr -d ' ')
RT_C_SHA=$(sha_of "$RT_C_BODY")
http POST /api/uploads "{\"bucket\":\"routed-demo\",\"key\":\"edge-pin.txt\",\"size\":$RT_C_LEN,\"sha256\":\"$RT_C_SHA\",\"content_type\":\"text/plain\"}"
expect_code "routed-demo upload C (preferred_node=node-1) -> 201" 201
check "upload C honored preferred_node=node-1" "\"node_id\":\"$NODE1_ID\"" "$BODY"
check "upload C upload_url targets node-1 (:8096)" "$NODE1_BASE/u/" "$BODY"
check "upload C reports matched_rule_id rule-b" '"matched_rule_id":"rule-b"' "$BODY"
RT_C_URL=$(url_field "$BODY" upload_url)
put_raw "$RT_C_URL" "$RT_C_BODY"
expect_code "PUT upload C to pinned node-1 -> 200" 200

# Object D: multipart upload honoring rule-a (payload_kind=backup -> mount on node-2).
RT_MP_BODY="multipart-backup-routed-to-mount"
RT_MP_LEN=$(printf '%s' "$RT_MP_BODY" | wc -c | tr -d ' ')
RT_MP_SHA=$(sha_of "$RT_MP_BODY")
http POST /api/multipart "{\"bucket\":\"routed-demo\",\"key\":\"mp-backup.bin\",\"content_type\":\"application/octet-stream\",\"expected_size\":$RT_MP_LEN,\"payload_kind\":\"backup\"}"
expect_code "POST /api/multipart with payload_kind=backup -> 201" 201
check "multipart routed to mount backend" '"backend":"mount"' "$BODY"
check "multipart routed to cold storage_class" '"storage_class":"cold"' "$BODY"
check "multipart reports matched_rule_id rule-a" '"matched_rule_id":"rule-a"' "$BODY"
check "multipart placed on node-2" "\"node_id\":\"$NODE2_ID\"" "$BODY"
RT_MP_UID=$(url_field "$BODY" upload_id)
http POST "/api/multipart/$RT_MP_UID/parts" "{\"upload_id\":\"$RT_MP_UID\",\"part_number\":1,\"size\":$RT_MP_LEN,\"sha256\":\"$RT_MP_SHA\"}"
expect_code "POST multipart routed part 1 ticket -> 201/200" 200
RT_MP_PURL=$(url_field "$BODY" upload_url)
put_raw "$RT_MP_PURL" "$RT_MP_BODY"
expect_code "PUT multipart routed part 1 -> 200" 200
http POST "/api/multipart/$RT_MP_UID/complete" "{\"upload_id\":\"$RT_MP_UID\",\"part_count\":1,\"total_size\":$RT_MP_LEN,\"sha256\":\"$RT_MP_SHA\"}"
expect_code "POST multipart routed complete ticket -> 200" 200
RT_MP_CURL=$(url_field "$BODY" complete_url)
abs_call POST "$RT_MP_CURL"
expect_code "POST multipart routed complete on node-2 -> 200" 200
if [ -f "$MOUNT_DIR2/routed-demo/mp-backup.bin" ]; then
  ok "multipart backup physically assembled on node-2 mount"
else
  bad "multipart backup missing from node-2 mount"
fi

# 11h-7. Live cutover: delete ALL routing rules, verify every previously routed
# object (local, mount single-shot, pinned node-1, mount multipart) STILL downloads
# with exact bytes and SHA-256!
for rid in rule-a rule-b rule-z; do
  admin_http DELETE "/admin/v1/routes/$rid" -H "Authorization: Bearer $OP_TOKEN"
  expect_code "DELETE /admin/v1/routes/$rid -> 204" 204
done
admin_http GET /admin/v1/routes -H "Authorization: Bearer $OP_TOKEN"
expect_code "GET /admin/v1/routes after cutover delete -> 200" 200
check "route table empty after deleting all 3 rules" '"total":0' "$BODY"

for pair in "plain.txt|$RT_A_BODY|$RT_A_SHA" "nightly.bak|$RT_B_BODY|$RT_B_SHA" "edge-pin.txt|$RT_C_BODY|$RT_C_SHA" "mp-backup.bin|$RT_MP_BODY|$RT_MP_SHA"; do
  OBJ_K=$(printf '%s' "$pair" | cut -d'|' -f1)
  OBJ_EXP=$(printf '%s' "$pair" | cut -d'|' -f2)
  OBJ_SHA=$(printf '%s' "$pair" | cut -d'|' -f3)
  http GET "/api/objects/routed-demo/$OBJ_K"
  expect_code "post-cutover GET ticket for $OBJ_K -> 200" 200
  DL_U=$(url_field "$BODY" download_url)
  dl_get "$DL_U"
  expect_code "post-cutover download $OBJ_K -> 200" 200
  printf '%s' "$OBJ_EXP" > "$EXPECT_FILE"
  if cmp -s "$TMP_BODY" "$EXPECT_FILE"; then
    ok "post-cutover download $OBJ_K bytes match exact original"
  else
    bad "post-cutover download $OBJ_K byte mismatch"
  fi
  GOT_SHA=$(shasum -a 256 "$TMP_BODY" | cut -d' ' -f1)
  check "post-cutover download $OBJ_K SHA-256 intact" "$OBJ_SHA" "$GOT_SHA"
done

# 11h-8. Activity ring + live WS AdminActivity frames for route mutations.
admin_get -H "Authorization: Bearer $OP_TOKEN" "$BASE/admin/v1/activity"
expect_code "GET /admin/v1/activity after route mutations -> 200" 200
for rk in route_created route_patched route_deleted; do
  if body_has "\"kind\":\"$rk\""; then
    ok "activity ring recorded $rk"
  else
    bad "activity ring missing $rk"
  fi
done

WS_RT_PY=$(mktemp /tmp/depot-smoke-wsrt.XXXXXX)
cat > "$WS_RT_PY" <<'PYWSRT'
import base64, json, os, socket, struct, sys, threading, time, urllib.request

HOST = "127.0.0.1"
PORT = 8095
TOKEN = os.environ["WS_TOKEN"]
TOPIC = "AdminActivity"

def ws_connect(path):
    s = socket.create_connection((HOST, PORT), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = (
        "GET " + path + " HTTP/1.1\r\n"
        "Host: " + HOST + ":" + str(PORT) + "\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: " + key + "\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode("ascii")
    s.sendall(req)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    return s, buf.split(b"\r\n\r\n", 1)[1]

def send_text(s, text):
    payload = text.encode("utf-8")
    mask = os.urandom(4)
    n = len(payload)
    if n < 126:
        hdr = struct.pack("!BB", 0x81, 0x80 | n)
    else:
        hdr = struct.pack("!BBH", 0x81, 0x80 | 126, n)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    s.sendall(hdr + mask + masked)

def read_frame(s, extra):
    buf = extra
    def need(k):
        nonlocal buf
        while len(buf) < k:
            chunk = s.recv(4096)
            if not chunk:
                return False
            buf += chunk
        return True
    if not need(2):
        return None, buf
    b1, b2 = buf[0], buf[1]
    ln = b2 & 0x7F
    idx = 2
    if ln == 126:
        if not need(4):
            return None, buf
        ln = struct.unpack("!H", buf[2:4])[0]
        idx = 4
    elif ln == 127:
        if not need(10):
            return None, buf
        ln = struct.unpack("!Q", buf[2:10])[0]
        idx = 10
    if not need(idx + ln):
        return None, buf
    data = buf[idx:idx + ln]
    buf = buf[idx + ln:]
    if (b1 & 0x0F) == 8:
        return None, buf
    return data.decode("utf-8", errors="replace"), buf

s, extra = ws_connect("/admin/v1/ws?access_token=" + TOKEN)
s.settimeout(5)
send_text(s, json.dumps({"type": "subscribe", "topic": TOPIC}))
sub_ack, extra = read_frame(s, extra)
frames = []
stop = threading.Event()
def reader():
    global extra
    while not stop.is_set():
        try:
            f, extra = read_frame(s, extra)
        except Exception:
            break
        if f is None:
            break
        frames.append(f)
t = threading.Thread(target=reader)
t.daemon = True
t.start()

hdrs = {"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"}
req1 = urllib.request.Request(
    "http://%s:%d/admin/v1/routes" % (HOST, PORT),
    data=json.dumps({"id": "ws-live-rule", "backend": "local", "storage_class": "hot"}).encode("utf-8"),
    method="POST", headers=hdrs)
urllib.request.urlopen(req1, timeout=5).read()
req2 = urllib.request.Request(
    "http://%s:%d/admin/v1/routes/ws-live-rule" % (HOST, PORT),
    method="DELETE", headers={"Authorization": "Bearer " + TOKEN})
urllib.request.urlopen(req2, timeout=5).read()

deadline = time.time() + 5
while time.time() < deadline:
    joined = "\n".join(frames)
    if '"kind":"route_created"' in joined and '"kind":"route_deleted"' in joined:
        break
    time.sleep(0.1)
stop.set()
s.close()
joined = "\n".join(frames)
ok1 = '"kind":"route_created"' in joined
ok2 = '"kind":"route_deleted"' in joined
print(("OK " if ok1 else "BAD ") + "WS AdminActivity streamed route_created live")
print(("OK " if ok2 else "BAD ") + "WS AdminActivity streamed route_deleted live")
sys.exit(0 if (ok1 and ok2) else 1)
PYWSRT
if WS_TOKEN="$OP_TOKEN" python3 "$WS_RT_PY" > /tmp/depot-smoke-wsrtout.$$ 2>&1; then
  while IFS= read -r wsline; do
    case "$wsline" in
      OK\ *) ok "${wsline#OK }" ;;
      *) : ;;
    esac
  done < /tmp/depot-smoke-wsrtout.$$
else
  WS_RT_BAD=0
  while IFS= read -r wsline; do
    case "$wsline" in
      BAD\ *) bad "${wsline#BAD }"; WS_RT_BAD=$((WS_RT_BAD + 1)) ;;
      OK\ *) ok "${wsline#OK }" ;;
      *) : ;;
    esac
  done < /tmp/depot-smoke-wsrtout.$$
  if [ "$WS_RT_BAD" -eq 0 ]; then
    bad "WS routing probe failed: $(tr '\n' ' ' < /tmp/depot-smoke-wsrtout.$$ | cut -c1-160)"
  fi
fi
rm -f /tmp/depot-smoke-wsrtout.$$ "$WS_RT_PY"

# Stop the restarted node-2 cleanly before section 12.
kill "$NODE2_PID" 2>/dev/null
wait "$NODE2_PID" 2>/dev/null
NODE2_PID=""

# ── 12. Processes still healthy ─────────────────────────────────────────────
if kill -0 "$GW_PID" 2>/dev/null; then
  ok "gateway process still running"
else
  bad "gateway process died"
fi
if kill -0 "$NODE1_PID" 2>/dev/null; then
  ok "storage node-1 process still running"
else
  bad "storage node-1 process died"
fi

http GET /api/stats
expect_code "GET /api/stats after churn -> 200" 200
check "stats auctions_run counts every ticket" "\"auctions_run\":" "$BODY"

# ── 12. Summary ────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  printf 'failed checks:%b\n' "$FAILED_NAMES"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  printf '\nnode-1 log:\n'; cat "$NODE1_LOG"
  printf '\nnode-2 log:\n'; cat "$NODE2_LOG"
  exit 1
fi
printf 'SMOKE E2E: ALL GREEN\n'
exit 0
