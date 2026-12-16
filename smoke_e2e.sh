#!/bin/sh
# smoke_e2e.sh — Depot v2 live HTTP E2E smoke test (control-plane gateway + storage node).
#
# Starts the REAL binaries — the storage node (node/node) FIRST, then the
# control-plane gateway (gateway/gateway) — against throwaway Local and Mount
# roots, and asserts the split's end-to-end contract:
#   • health & stats on :8095 (gateway) and :8096 (node), bucket CRUD
#   • POST /api/uploads -> direct raw PUT to the node's upload_url -> catalog lists the object
#   • upload replay (410), tampered sig/params (403), wrong size/sha256 (400),
#     pre-upload quota rejection (422), duplicate idempotency_key (409)
#   • GET /api/objects/{bucket}/{key} -> direct GET on download_url -> exact bytes + ETag,
#     download replay (410)
#   • Mount round-trip, then removing .depot-mounted -> 503 BackendDown without
#     corrupting the catalog
#   • DELETE /api/objects/{bucket}/{key} (204) -> async blob removal on $LOCAL_ROOT
#     with /node/stats delete_events >= 1
#   • gateway restart with DEPOT_CATALOG_FILE reloads the catalog and mints fresh
#     working download URLs
#
# START ORDER IS CRITICAL: the storage node is the proto::ObjectChanged SUBSCRIBER
# and creates /tmp/depot-events.sock; the gateway is the ONE publisher and
# attaches second (a declared binding the broker cannot honor fails birth).
#
# Usage: sh smoke_e2e.sh          (from the repo root; exits 0 = all green)

set -u

BIND="127.0.0.1:8095"
BASE="http://$BIND"
NODE_BIND="127.0.0.1:8096"
NODE_BASE="http://$NODE_BIND"
SOCK="/tmp/depot-events.sock"
GW_BIN="./gateway/gateway"
NODE_BIN="./node/node"
NODE_ID="node-e2e"
SECRET="depot-smoke-ticket-secret-0123456789"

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

# node_http <method> <path> -> sets CODE and BODY (node :8096)
node_http() {
  BODY=$(curl -s -m 10 -o - -w '\n%{http_code}' -X "$1" "$NODE_BASE$2" 2>/dev/null)
  CODE=$(printf '%s' "$BODY" | tail -n 1)
  BODY=$(printf '%s' "$BODY" | sed '$d')
}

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
  [ -n "${NODE_PID:-}" ] && kill "$NODE_PID" 2>/dev/null
  wait 2>/dev/null
  rm -f "$SOCK"
  [ -n "${LOCAL_ROOT:-}" ] && rm -rf "$LOCAL_ROOT"
  [ -n "${MOUNT_DIR:-}" ] && rm -rf "$MOUNT_DIR"
  [ -n "${CAT_FILE:-}" ] && rm -f "$CAT_FILE"
  [ -n "${GW_LOG:-}" ] && rm -f "$GW_LOG"
  [ -n "${NODE_LOG:-}" ] && rm -f "$NODE_LOG"
  [ -n "${TMP_BODY:-}" ] && rm -f "$TMP_BODY"
  [ -n "${TMP_HDR:-}" ] && rm -f "$TMP_HDR"
  [ -n "${EXPECT_FILE:-}" ] && rm -f "$EXPECT_FILE"
}
trap cleanup EXIT INT TERM

# ── 0. Preflight ─────────────────────────────────────────────────────────────
printf 'Depot v2 live E2E smoke test (control-plane gateway + storage node)\n'

for b in "$GW_BIN" "$NODE_BIN"; do
  if [ ! -x "$b" ]; then
    printf 'FATAL: %s missing — run `hale build ./gateway` / `hale build ./node` first\n' "$b"
    exit 2
  fi
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  printf 'FATAL: something is already listening on %s\n' "$BIND"
  exit 2
fi
if curl -s -m 1 -o /dev/null "$NODE_BASE/healthz" 2>/dev/null; then
  printf 'FATAL: something is already listening on %s\n' "$NODE_BIND"
  exit 2
fi

LOCAL_ROOT=$(mktemp -d /tmp/depot-smoke-local.XXXXXX)
MOUNT_DIR=$(mktemp -d /tmp/depot-smoke-mount.XXXXXX)
touch "$MOUNT_DIR/.depot-mounted"
CAT_FILE=$(mktemp /tmp/depot-smoke-catalog.XXXXXX)
rm -f "$CAT_FILE"
GW_LOG=$(mktemp /tmp/depot-smoke-gw.XXXXXX)
NODE_LOG=$(mktemp /tmp/depot-smoke-node.XXXXXX)
TMP_BODY=$(mktemp /tmp/depot-smoke-body.XXXXXX)
TMP_HDR=$(mktemp /tmp/depot-smoke-hdr.XXXXXX)
EXPECT_FILE=$(mktemp /tmp/depot-smoke-expect.XXXXXX)

# ── 1. Boot: storage node FIRST (it creates the socket), then gateway ───────
rm -f "$SOCK"
DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_LOCAL_ROOT="$LOCAL_ROOT" \
  DEPOT_MOUNT_DIR="$MOUNT_DIR" \
  DEPOT_GATEWAY_URL="$BASE" \
  DEPOT_NODE_ID="$NODE_ID" \
  "$NODE_BIN" >"$NODE_LOG" 2>&1 &
NODE_PID=$!

i=0
while [ $i -lt 100 ]; do
  [ -S "$SOCK" ] && break
  sleep 0.1
  i=$((i + 1))
done
if [ -S "$SOCK" ]; then
  ok "storage node created $SOCK"
else
  bad "storage node did not create $SOCK"
  printf '\nnode log:\n'; cat "$NODE_LOG"
  exit 1
fi

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$NODE_BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$NODE_BASE/healthz" 2>/dev/null; then
  ok "storage node serving on $NODE_BIND (start order: node -> gateway)"
else
  bad "storage node never became healthy on $NODE_BIND"
  printf '\nnode log:\n'; cat "$NODE_LOG"
  exit 1
fi

DEPOT_TICKET_SECRET="$SECRET" \
  DEPOT_CATALOG_FILE="$CAT_FILE" \
  DEPOT_NODE_URL="$NODE_BASE" \
  DEPOT_NODE_ID="$NODE_ID" \
  "$GW_BIN" >"$GW_LOG" 2>&1 &
GW_PID=$!

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  ok "control-plane gateway serving on $BIND"
else
  bad "gateway never became healthy on $BIND"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  exit 1
fi

# ── 2. Health & stats on BOTH ports + static fallback ───────────────────────
http GET /healthz
expect_code "gateway GET /healthz -> 200" 200
check "gateway healthz ok" '"ok":true' "$BODY"
check "gateway healthz service" '"service":"depot"' "$BODY"

http GET /
expect_code "gateway GET / -> 200" 200
check "GET / is HTML index" '<h1>Depot' "$BODY"
check "index documents presigned uploads" '/api/uploads' "$BODY"
check "index documents download tickets" '/api/objects/{bucket}/{key}' "$BODY"

http GET /nope
expect_code "gateway GET /nope -> 404 (fallback)" 404

node_http GET /healthz
expect_code "node GET /healthz -> 200" 200
check "node healthz ok" '"ok":true' "$BODY"
check "node healthz service" '"service":"depot-node"' "$BODY"
check "node healthz node_id" "\"node_id\":\"$NODE_ID\"" "$BODY"

node_http GET /node/stats
expect_code "node GET /node/stats -> 200" 200
check "node stats local_ok" '"local_ok":true' "$BODY"
check "node stats mount_ok (sentinel present)" '"mount_ok":true' "$BODY"
check "node stats object unconfigured" '"object_configured":false' "$BODY"
check "node stats node_id" "\"node_id\":\"$NODE_ID\"" "$BODY"

http GET /api/stats
expect_code "gateway GET /api/stats -> 200" 200
check "stats starts empty" '"buckets":0' "$BODY"
check "stats default_node_id" "\"default_node_id\":\"$NODE_ID\"" "$BODY"
check "stats default_node_url" "\"default_node_url\":\"$NODE_BASE\"" "$BODY"
check "stats tickets_minted starts 0" '"tickets_minted":0' "$BODY"
check "stats commits_recorded starts 0" '"commits_recorded":0' "$BODY"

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
UPLOAD_URL=$(url_field "$BODY" upload_url)
check "upload_url targets the node" "$NODE_BASE/u/" "$UPLOAD_URL"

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

if [ -f "$LOCAL_ROOT/docs/greeting.txt" ]; then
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

# SHA-256 law on disk: the node stored the exact bytes.
STORED="$LOCAL_ROOT/docs/greeting.txt"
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
DL_URL=$(url_field "$BODY" download_url)
check "download_url targets the node" "$NODE_BASE/d/" "$DL_URL"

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
MOUNT_URL=$(url_field "$BODY" upload_url)
put_raw "$MOUNT_URL" "$MOUNT_PAYLOAD"
expect_code "PUT mount upload_url -> 200" 200
check "mount put sha256" "\"sha256\":\"$MOUNT_SHA\"" "$BODY"

if [ -f "$MOUNT_DIR/share/report.txt" ]; then
  ok "Mount payload landed on the mount"
else
  bad "Mount payload missing on the mount at $MOUNT_DIR/share/report.txt"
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

# Unmount: rename the sentinel away (the mount-liveness law keys on it).
mv "$MOUNT_DIR/.depot-mounted" "$MOUNT_DIR/.depot-mounted.off"

# The control plane never touches storage: metadata and ticket minting still work.
http GET /api/objects/share/report.txt
expect_code "GET object metadata while unmounted -> 200 (control plane intact)" 200
UNMOUNT_URL=$(url_field "$BODY" download_url)
dl_get "$UNMOUNT_URL"
expect_code "GET download_url on UNMOUNTED mount -> 503 BackendDown" 503
check "unmounted mount error message" 'mount unavailable' "$(cat "$TMP_BODY")"

node_http GET /node/stats
expect_code "node GET /node/stats while unmounted -> 200" 200
check "node stats mount_ok false while unmounted" '"mount_ok":false' "$BODY"
check "node stats local_ok still true" '"local_ok":true' "$BODY"

# The catalog was NOT corrupted by the failed transfer.
http GET /api/buckets/share/objects
expect_code "catalog intact while mount is down -> 200" 200
check "catalog still lists the mount object" '"key":"report.txt"' "$BODY"
check "catalog object list total" '"total":1' "$BODY"
http GET /api/buckets/share
check "bucket object_count intact while mount is down" '"object_count":1' "$BODY"
check "bucket used_bytes intact while mount is down" "\"used_bytes\":$MOUNT_LEN" "$BODY"

# Remount -> the backend comes back (liveness is dynamic, not cached).
mv "$MOUNT_DIR/.depot-mounted.off" "$MOUNT_DIR/.depot-mounted"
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
  DEPOT_NODE_URL="$NODE_BASE" \
  DEPOT_NODE_ID="$NODE_ID" \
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

# ── 9. DELETE -> async blob removal on $LOCAL_ROOT + node delete_events ─────
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE /api/objects/docs/greeting.txt -> 204" 204
http GET /api/objects/docs/greeting.txt
expect_code "GET deleted object -> 404" 404
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE already-deleted object -> 404" 404

# Async blob removal: the gateway publishes ObjectChanged "deleted" and the node
# purges the blob from the matching backend on its bus subscription.
i=0
while [ $i -lt 50 ]; do
  [ -f "$LOCAL_ROOT/docs/greeting.txt" ] || break
  sleep 0.1
  i=$((i + 1))
done
if [ -f "$LOCAL_ROOT/docs/greeting.txt" ]; then
  bad "async blob removal did not purge \$LOCAL_ROOT/docs/greeting.txt"
else
  ok "async blob removal purged the local blob"
fi

node_http GET /node/stats
expect_code "node GET /node/stats after delete -> 200" 200
UPLOADS_DONE=$(printf '%s' "$BODY" | sed -n 's/.*"uploads_completed":\([0-9]*\).*/\1/p')
if [ "${UPLOADS_DONE:-0}" -ge 1 ]; then
  ok "node stats uploads_completed >= 1 (got $UPLOADS_DONE)"
else
  bad "node stats uploads_completed expected >= 1 (got ${UPLOADS_DONE:-none})"
fi
DELETE_EVENTS=$(printf '%s' "$BODY" | sed -n 's/.*"delete_events":\([0-9]*\).*/\1/p')
if [ "${DELETE_EVENTS:-0}" -ge 1 ]; then
  ok "node stats delete_events >= 1 (got $DELETE_EVENTS)"
else
  bad "node stats delete_events expected >= 1 (got ${DELETE_EVENTS:-none})"
fi
PUT_EVENTS=$(printf '%s' "$BODY" | sed -n 's/.*"put_events":\([0-9]*\).*/\1/p')
if [ "${PUT_EVENTS:-0}" -ge 3 ]; then
  ok "node stats put_events >= 3 (got $PUT_EVENTS)"
else
  bad "node stats put_events expected >= 3 (got ${PUT_EVENTS:-none})"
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

# ── 11. Both processes still healthy ────────────────────────────────────────
if kill -0 "$GW_PID" 2>/dev/null; then
  ok "gateway process still running"
else
  bad "gateway process died"
fi
if kill -0 "$NODE_PID" 2>/dev/null; then
  ok "storage node process still running"
else
  bad "storage node process died"
fi

http GET /api/stats
expect_code "GET /api/stats after churn -> 200" 200

# ── 12. Summary ────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  printf 'failed checks:%b\n' "$FAILED_NAMES"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  printf '\nnode log:\n'; cat "$NODE_LOG"
  exit 1
fi
printf 'SMOKE E2E: ALL GREEN\n'
exit 0
