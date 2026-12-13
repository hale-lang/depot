#!/bin/sh
# smoke_e2e.sh — Depot live HTTP E2E smoke test (QA, Stage 6).
#
# Starts the REAL binaries (replicator + gateway) against throwaway LocalFs and
# NAS roots, exercises the full HTTP surface, and asserts every SPEC.md law:
#   healthz / index / stats, bucket CRUD, object PUT/GET/DELETE, SHA-256 integrity,
#   quota rejection, idempotency conflict, path-traversal rejection,
#   NAS mounted round-trip, NAS unmounted -> BackendDown (mount-liveness law),
#   delete codes (204), 404s, non-empty bucket Conflict.
#
# START ORDER IS CRITICAL (SEAMS.md gotcha 25): the gateway's birth hard-fails if
# /tmp/depot-events.sock does not exist, because a declared binding the broker
# cannot honor fails the declaring locus's birth. The replicator (the SUBSCRIBER)
# creates the socket — so: rm socket -> start replicator -> wait for socket ->
# start gateway.
#
# Usage: sh smoke_e2e.sh          (from the repo root; exits 0 = all green)

set -u

BIND="127.0.0.1:8095"
BASE="http://$BIND"
SOCK="/tmp/depot-events.sock"
GW_BIN="./gateway/gateway"
REP_BIN="./replicator/replicator"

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

# http <method> <path> [json-body] -> sets CODE and BODY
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

# expect_code <name> <code>
expect_code() { check "$1" "$2" "$CODE"; }

sha_of() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }

cleanup() {
  [ -n "${GW_PID:-}" ] && kill "$GW_PID" 2>/dev/null
  [ -n "${REP_PID:-}" ] && kill "$REP_PID" 2>/dev/null
  wait 2>/dev/null
  rm -f "$SOCK"
  [ -n "${LOCAL_ROOT:-}" ] && rm -rf "$LOCAL_ROOT"
  [ -n "${NAS_MOUNT:-}" ] && rm -rf "$NAS_MOUNT"
  [ -n "${GW_LOG:-}" ] && rm -f "$GW_LOG"
  [ -n "${REP_LOG:-}" ] && rm -f "$REP_LOG"
}
trap cleanup EXIT INT TERM

# ── 0. Preflight ─────────────────────────────────────────────────────────────
printf 'Depot live E2E smoke test\n'

for b in "$GW_BIN" "$REP_BIN"; do
  if [ ! -x "$b" ]; then
    printf 'FATAL: %s missing — run `hale build` on that seed first\n' "$b"
    exit 2
  fi
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  printf 'FATAL: something is already listening on %s\n' "$BIND"
  exit 2
fi

LOCAL_ROOT=$(mktemp -d /tmp/depot-smoke-local.XXXXXX)
NAS_MOUNT=$(mktemp -d /tmp/depot-smoke-nas.XXXXXX)
touch "$NAS_MOUNT/.depot-mounted"
GW_LOG=$(mktemp /tmp/depot-smoke-gw.XXXXXX)
REP_LOG=$(mktemp /tmp/depot-smoke-rep.XXXXXX)

# ── 1. Boot: replicator FIRST, then gateway (gotcha 25) ──────────────────────
rm -f "$SOCK"
"$REP_BIN" >"$REP_LOG" 2>&1 &
REP_PID=$!

i=0
while [ $i -lt 100 ]; do
  [ -S "$SOCK" ] && break
  sleep 0.1
  i=$((i + 1))
done
if [ -S "$SOCK" ]; then
  ok "replicator created $SOCK"
else
  bad "replicator did not create $SOCK"
  printf '\nreplicator log:\n'; cat "$REP_LOG"
  exit 1
fi

DEPOT_LOCAL_ROOT="$LOCAL_ROOT" DEPOT_NAS_MOUNT="$NAS_MOUNT" \
  "$GW_BIN" >"$GW_LOG" 2>&1 &
GW_PID=$!

i=0
while [ $i -lt 100 ]; do
  curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
if curl -s -m 1 -o /dev/null "$BASE/healthz" 2>/dev/null; then
  ok "gateway serving on $BIND (start order: replicator -> gateway)"
else
  bad "gateway never became healthy on $BIND"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  exit 1
fi

# ── 2. Static fallback: healthz, index, 404 ─────────────────────────────────
http GET /healthz
expect_code "GET /healthz -> 200" 200
check    "GET /healthz body" '"ok":true' "$BODY"
check    "GET /healthz service" '"service":"depot"' "$BODY"

http GET /
expect_code "GET / -> 200" 200
check    "GET / is HTML index" '<h1>Depot' "$BODY"

http GET /nope
expect_code "GET /nope -> 404 (fallback)" 404

# ── 3. Stats before anything ────────────────────────────────────────────────
http GET /api/stats
expect_code "GET /api/stats -> 200" 200
check "stats starts empty" '"buckets":0' "$BODY"
check "stats local_ok true" '"local_ok":true' "$BODY"
check "stats nas_ok true (sentinel present)" '"nas_ok":true' "$BODY"
check "stats s3 not configured" '"s3_configured":false' "$BODY"

# ── 4. Bucket CRUD ──────────────────────────────────────────────────────────
http POST /api/buckets '{"name":"docs"}'
expect_code "POST /api/buckets -> 201" 201
check "bucket defaults to local_fs" '"backend":"local_fs"' "$BODY"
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

http GET /api/buckets
expect_code "GET /api/buckets -> 200" 200
check "bucket list total" '"total":1' "$BODY"

# ── 5. Object PUT/GET/DELETE + SHA-256 integrity ────────────────────────────
PAYLOAD="hello depot e2e"
WANT_SHA=$(sha_of "$PAYLOAD")
PLEN=$(printf '%s' "$PAYLOAD" | wc -c | tr -d ' ')

http POST /api/objects "{\"bucket\":\"docs\",\"key\":\"greeting.txt\",\"body\":\"$PAYLOAD\",\"content_type\":\"text/plain\"}"
expect_code "POST /api/objects -> 201" 201
check "put canonical id" '"id":"docs/greeting.txt"' "$BODY"
check "put size is byte length" "\"size\":$PLEN" "$BODY"
check "put sha256 matches local shasum" "\"sha256\":\"$WANT_SHA\"" "$BODY"
check "put content_type" '"content_type":"text/plain"' "$BODY"

http GET /api/objects/docs/greeting.txt
expect_code "GET object -> 200" 200
check "get body round-trip" "\"body\":\"$PAYLOAD\"" "$BODY"
check "get meta sha256" "\"sha256\":\"$WANT_SHA\"" "$BODY"

# SHA-256 law on disk: the stored file's bytes hash to the same digest.
STORED="$LOCAL_ROOT/docs/greeting.txt"
if [ -f "$STORED" ]; then
  DISK_SHA=$(shasum -a 256 "$STORED" | cut -d' ' -f1)
  check "LocalFs on-disk bytes hash to the recorded sha256" "$WANT_SHA" "$DISK_SHA"
else
  bad "LocalFs payload missing at $STORED"
fi

http GET /api/buckets/docs/objects
expect_code "GET /api/buckets/docs/objects -> 200" 200
check "object list total" '"total":1' "$BODY"
check "object list has the key" '"key":"greeting.txt"' "$BODY"

http GET /api/buckets/docs
check "bucket used_bytes tracks object" "\"used_bytes\":$PLEN" "$BODY"
check "bucket object_count tracks object" '"object_count":1' "$BODY"

# Overwrite: same key, bigger body -> net-delta accounting
PAYLOAD2="hello depot e2e, overwritten!"
WANT_SHA2=$(sha_of "$PAYLOAD2")
http POST /api/objects "{\"bucket\":\"docs\",\"key\":\"greeting.txt\",\"body\":\"$PAYLOAD2\"}"
expect_code "POST overwrite -> 201" 201
check "overwrite sha256 updated" "\"sha256\":\"$WANT_SHA2\"" "$BODY"
http GET /api/buckets/docs
check "overwrite used_bytes is net size" "\"used_bytes\":$(printf '%s' "$PAYLOAD2" | wc -c | tr -d ' ')" "$BODY"
check "overwrite keeps object_count at 1" '"object_count":1' "$BODY"

# ── 6. Idempotency law ─────────────────────────────────────────────────────
http POST /api/objects '{"bucket":"docs","key":"idem.txt","body":"one","idempotency_key":"k-1"}'
expect_code "POST with idempotency_key -> 201" 201
http POST /api/objects '{"bucket":"docs","key":"idem2.txt","body":"two","idempotency_key":"k-1"}'
expect_code "POST duplicate idempotency_key -> 409 Conflict" 409
check "duplicate idempotency message" 'duplicate idempotency key' "$BODY"

# ── 7. Validation law (path traversal + bad bucket) ────────────────────────
http POST /api/objects '{"bucket":"docs","key":"../etc/passwd","body":"pwn"}'
expect_code "POST traversal key -> 422 Invalid" 422
check "traversal rejected as invalid key" '"Invalid"' "$BODY"
http POST /api/objects '{"bucket":"docs","key":"/abs/path","body":"pwn"}'
expect_code "POST absolute key -> 422 Invalid" 422
http POST /api/buckets '{"name":"BAD_NAME"}'
expect_code "POST bad bucket name -> 422 Invalid" 422

# ── 8. Quota law ───────────────────────────────────────────────────────────
http POST /api/buckets '{"name":"tiny","max_bytes":10}'
expect_code "POST tiny bucket (max_bytes 10) -> 201" 201
http POST /api/objects '{"bucket":"tiny","key":"big.txt","body":"0123456789X"}'
expect_code "POST 11 bytes into 10-byte bucket -> 422 QuotaExceeded" 422
check "quota error kind" '"QuotaExceeded"' "$BODY"
http GET /api/objects/tiny/big.txt
expect_code "quota-rejected object was never written -> 404" 404
http POST /api/objects '{"bucket":"tiny","key":"ok.txt","body":"0123456789"}'
expect_code "POST exactly-at-quota bytes -> 201" 201

# ── 9. NAS: mounted round-trip, then unmounted -> BackendDown ──────────────
http POST /api/buckets '{"name":"share","backend":"nas"}'
expect_code "POST nas bucket -> 201" 201
check "bucket backend nas" '"backend":"nas"' "$BODY"

http POST /api/objects '{"bucket":"share","key":"report.txt","body":"nas mounted data"}'
expect_code "POST to mounted NAS -> 201" 201
NAS_WANT_SHA=$(sha_of "nas mounted data")
check "nas put sha256" "\"sha256\":\"$NAS_WANT_SHA\"" "$BODY"

NAS_FILE="$NAS_MOUNT/share/report.txt"
if [ -f "$NAS_FILE" ]; then
  ok "NAS payload landed on the mount ($NAS_FILE)"
else
  bad "NAS payload missing on the mount at $NAS_FILE"
fi

http GET /api/objects/share/report.txt
expect_code "GET from mounted NAS -> 200" 200
check "nas get body round-trip" '"body":"nas mounted data"' "$BODY"

# Unmount: rename the sentinel away (the mount-liveness law keys on it).
mv "$NAS_MOUNT/.depot-mounted" "$NAS_MOUNT/.depot-mounted.off"

http POST /api/objects '{"bucket":"share","key":"lost.txt","body":"must not land anywhere"}'
expect_code "POST to UNMOUNTED NAS -> 422 BackendDown" 422
check "unmounted nas error kind" '"BackendDown"' "$BODY"
check "unmounted nas error message" 'nas mount unavailable' "$BODY"

http GET /api/objects/share/report.txt
expect_code "GET from UNMOUNTED NAS -> 422 BackendDown" 422

# Mount-liveness law: nothing may have been silently written onto the LOCAL root.
if [ -f "$LOCAL_ROOT/share/lost.txt" ]; then
  bad "unmounted NAS write leaked onto the local root!"
else
  ok "unmounted NAS write did NOT leak onto the local root"
fi
if [ -f "$NAS_MOUNT/share/lost.txt" ]; then
  bad "unmounted NAS write landed on the dead mount!"
else
  ok "unmounted NAS write did NOT land on the dead mount"
fi

http GET /api/stats
check "stats nas_ok false while unmounted" '"nas_ok":false' "$BODY"
check "stats local_ok still true" '"local_ok":true' "$BODY"

# Remount -> the backend comes back (liveness is dynamic, not cached).
mv "$NAS_MOUNT/.depot-mounted.off" "$NAS_MOUNT/.depot-mounted"
http GET /api/objects/share/report.txt
expect_code "GET after remount -> 200" 200

# ── 10. Delete laws ────────────────────────────────────────────────────────
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE object -> 204" 204
http GET /api/objects/docs/greeting.txt
expect_code "GET deleted object -> 404" 404
http DELETE /api/objects/docs/greeting.txt
expect_code "DELETE already-deleted object -> 404" 404

http DELETE /api/buckets/docs
expect_code "DELETE non-empty bucket -> 409 Conflict" 409

# `tiny` is only empty once its exactly-at-quota object is removed.
http DELETE /api/objects/tiny/ok.txt
expect_code "DELETE tiny's object -> 204" 204
http DELETE /api/buckets/tiny
expect_code "DELETE now-empty bucket -> 204" 204
http GET /api/buckets/tiny
expect_code "GET deleted bucket -> 404" 404

# ── 11. Health of the process pair ─────────────────────────────────────────
if grep -qiE 'error|failure|panic' "$GW_LOG"; then
  bad "gateway log contains errors"
  printf '\ngateway log:\n'; cat "$GW_LOG"
else
  ok "gateway log clean"
fi

http GET /api/stats
expect_code "GET /api/stats after churn -> 200" 200

# ── 12. Summary ────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  printf 'failed checks:%b\n' "$FAILED_NAMES"
  printf '\ngateway log:\n'; cat "$GW_LOG"
  printf '\nreplicator log:\n'; cat "$REP_LOG"
  exit 1
fi
printf 'SMOKE E2E: ALL GREEN\n'
exit 0
