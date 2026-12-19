#!/bin/sh
# Depot — per-host storage-node installer (Habitat [dna.host.node] install/uninstall hook).
#
#   install     materialise one depot storage node on this host: copy the
#               built node binary into the node's own home and write the
#               launcher that runs it with the flags below.
#   uninstall   stop the node (SIGTERM via its pid file) and remove what
#               install created.
#
# POSIX sh only (`sh -n` clean). `--plan` prints every action it would take
# and exits 0 without touching the host — the Habitat-facing dry run.
#
# The node binary is built by the toolchain, not by this script:
#     hale build ./apps/node      (lands at apps/node/node)

set -eu

prog=$(basename "$0")

usage() {
  cat <<'USAGE'
usage: sh apps/node/install.sh <install|uninstall> [options]

  install      copy the built depot-node binary into the node's home and
               write its env file, launcher and flags.
  uninstall    stop a running node and remove what install created.

Options (accepted as `--flag value` or `--flag=value`):
  --id <id>                 node identity; also names the node's home (required).
  --gateway <url>           gateway base URL the node reports to (install: required).
  --nats <url>              broker URL; empty disables NATS
                            (env DEPOT_NATS_URL, default nats://127.0.0.1:4222).
  --port <n>                HTTP listen port
                            (env DEPOT_NODE_PORT, default 8096).
  --public-url <url>        URL this node advertises
                            (env DEPOT_NODE_PUBLIC_URL, default http://127.0.0.1:<port>).
  --local-root <dir>        local storage driver root (default <home>/data/local).
  --mount-dir <dir>         mount storage driver directory (default <home>/data/mnt).
  --capacity-bytes <n>      advertised capacity, a positive integer
                            (env DEPOT_NODE_CAPACITY_BYTES, default 1073741824).
  --home <dir>              node home (env DEPOT_NODE_HOME, default $HOME/.depot/nodes/<id>).
  --keep-data               uninstall keeps the node home and its data dirs.
  --plan                    print every action and exit 0 without mutating the host.
  -h, --help                print this usage and exit 0.

No secret is written by this script or printed: point the node at its gateway
and broker by URL. Re-running install is idempotent: it refreshes the binary,
env file and launcher in place.
USAGE
}

die() {
  printf '%s: %s\n' "$prog" "$1" >&2
  exit 2
}

note() { printf '%s\n' "$*"; }
plan() { printf 'plan: %s\n' "$*"; }

cmd=""
dry=0
keep_data=0
node_id=""
gateway=""
nats_url="${DEPOT_NATS_URL:-nats://127.0.0.1:4222}"
port="${DEPOT_NODE_PORT:-8096}"
public_url="${DEPOT_NODE_PUBLIC_URL:-}"
local_root=""
mount_dir=""
capacity="${DEPOT_NODE_CAPACITY_BYTES:-1073741824}"
node_home="${DEPOT_NODE_HOME:-}"

set_flag() {
  case "$1" in
    --id) node_id=$2 ;;
    --gateway) gateway=$2 ;;
    --nats) nats_url=$2 ;;
    --port) port=$2 ;;
    --public-url) public_url=$2 ;;
    --local-root) local_root=$2 ;;
    --mount-dir) mount_dir=$2 ;;
    --capacity-bytes) capacity=$2 ;;
    --home) node_home=$2 ;;
    *) die "unknown option $1" ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    install|uninstall)
      [ -z "$cmd" ] || die "more than one command given: $cmd and $1"
      cmd=$1
      shift
      ;;
    --plan) dry=1; shift ;;
    --keep-data) keep_data=1; shift ;;
    --id|--gateway|--nats|--port|--public-url|--local-root|--mount-dir|--capacity-bytes|--home)
      [ $# -ge 2 ] || die "$1 needs a value"
      set_flag "$1" "$2"
      shift 2
      ;;
    --id=*|--gateway=*|--nats=*|--port=*|--public-url=*|--local-root=*|--mount-dir=*|--capacity-bytes=*|--home=*)
      set_flag "${1%%=*}" "${1#*=}"
      shift
      ;;
    *) die "unknown argument '$1' (try --help)" ;;
  esac
done

[ -n "$cmd" ] || { usage >&2; exit 2; }

# ── input validation ────────────────────────────────────────────────────────

is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$1" -gt 0 ] 2>/dev/null
}

no_single_quote() {
  case "$2" in
    *"'"*) die "$1 must not contain a single quote (got: $2)" ;;
  esac
}

check_id() {
  case "$node_id" in
    '') die "--id is required (a name of [A-Za-z0-9._-])" ;;
    *[!A-Za-z0-9._-]*) die "--id must be [A-Za-z0-9._-]+ (got '$node_id')" ;;
  esac
}

check_home() {
  [ -n "$node_home" ] || die "no node home: pass --id <id> or --home <dir>"
  case "$node_home" in
    ''|/) die "refusing node home '$node_home'" ;;
  esac
}

# Resolve the node home from --home / DEPOT_NODE_HOME / $HOME/.depot/nodes/<id>.
resolve_home() {
  if [ -z "$node_home" ]; then
    [ -n "${HOME:-}" ] || die "HOME is unset; pass --home <dir>"
    node_home="$HOME/.depot/nodes/$node_id"
  fi
}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH= cd -- "$script_dir/../.." && pwd)
src_bin="$repo_root/apps/node/node"

# ── actions (every mutation goes through these so --plan is exact) ─────────

act_mkdir() {
  if [ "$dry" -eq 1 ]; then
    plan "mkdir -p $1"
  else
    mkdir -p "$1"
  fi
}

act_install_bin() {
  if [ -f "$src_bin" ]; then
    if [ "$dry" -eq 1 ]; then
      plan "install -m 0755 $src_bin $node_home/bin/depot-node"
    else
      cp "$src_bin" "$node_home/bin/depot-node"
      chmod 0755 "$node_home/bin/depot-node"
    fi
  else
    [ "$dry" -eq 1 ] || die "node binary not found at $src_bin — build it first: hale build ./apps/node"
    plan "install -m 0755 $src_bin $node_home/bin/depot-node   # build first: hale build ./apps/node"
  fi
}

act_write_env() {
  target="$node_home/depot-node.env"
  if [ "$dry" -eq 1 ]; then
    plan "write $target (0600):"
    printf "        DEPOT_NODE_ID='%s'\n" "$node_id"
    printf "        DEPOT_NODE_PORT='%s'\n" "$port"
    printf "        DEPOT_NATS_URL='%s'\n" "$nats_url"
    printf "        DEPOT_NODE_PUBLIC_URL='%s'\n" "$public_url"
    printf "        DEPOT_GATEWAY_URL='%s'\n" "$gateway"
    printf "        DEPOT_LOCAL_ROOT='%s'\n" "$local_root"
    printf "        DEPOT_MOUNT_DIR='%s'\n" "$mount_dir"
    printf "        DEPOT_NODE_CAPACITY_BYTES='%s'\n" "$capacity"
  else
    (
      umask 077
      {
        printf "DEPOT_NODE_ID='%s'\n" "$node_id"
        printf "DEPOT_NODE_PORT='%s'\n" "$port"
        printf "DEPOT_NATS_URL='%s'\n" "$nats_url"
        printf "DEPOT_NODE_PUBLIC_URL='%s'\n" "$public_url"
        printf "DEPOT_GATEWAY_URL='%s'\n" "$gateway"
        printf "DEPOT_LOCAL_ROOT='%s'\n" "$local_root"
        printf "DEPOT_MOUNT_DIR='%s'\n" "$mount_dir"
        printf "DEPOT_NODE_CAPACITY_BYTES='%s'\n" "$capacity"
      } > "$target"
    )
  fi
}

act_write_launcher() {
  target="$node_home/run.sh"
  if [ "$dry" -eq 1 ]; then
    plan "write $target (0755): exec \"\$DIR/bin/depot-node\" with the flags from depot-node.env"
    return 0
  fi
  cat > "$target" <<'LAUNCHER'
#!/bin/sh
# generated by depot apps/node/install.sh — re-run install to change it.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$DIR/depot-node.env"
printf '%s\n' "$$" > "$DIR/node.pid"
exec "$DIR/bin/depot-node" \
  --port "$DEPOT_NODE_PORT" \
  --nats "$DEPOT_NATS_URL" \
  --node-id "$DEPOT_NODE_ID" \
  --public-url "$DEPOT_NODE_PUBLIC_URL" \
  --gateway-url "$DEPOT_GATEWAY_URL" \
  --local-root "$DEPOT_LOCAL_ROOT" \
  --mount-dir "$DEPOT_MOUNT_DIR" \
  --capacity-bytes "$DEPOT_NODE_CAPACITY_BYTES"
LAUNCHER
  chmod 0755 "$target"
}

# ── install ─────────────────────────────────────────────────────────────────

install_node() {
  check_id
  [ -n "$gateway" ] || die "--gateway is required for install (the gateway base URL)"
  is_uint "$port" || die "--port must be a positive integer (got '$port')"
  [ "$port" -lt 65536 ] || die "--port must be 1..65535 (got '$port')"
  is_uint "$capacity" || die "--capacity-bytes must be a positive integer (got '$capacity')"
  [ -n "$local_root" ] || local_root="$node_home/data/local"
  [ -n "$public_url" ] || public_url="http://127.0.0.1:$port"

  for pair in "--id:$node_id" "--gateway:$gateway" "--nats:$nats_url" \
              "--public-url:$public_url" "--local-root:$local_root" \
              "--mount-dir:$mount_dir" "--home:$node_home"; do
    no_single_quote "${pair%%:*}" "${pair#*:}"
  done
  [ -n "$local_root" ] || local_root="$node_home/data/local"
  [ -n "$mount_dir" ] || mount_dir="$node_home/data/mnt"

  note "depot-node install: id=$node_id port=$port gateway=$gateway nats=${nats_url:-<disabled>} home=$node_home"
  act_mkdir "$node_home"
  act_mkdir "$node_home/bin"
  act_mkdir "$local_root"
  act_mkdir "$mount_dir"
  act_install_bin
  act_write_env
  act_write_launcher

  if [ "$dry" -eq 1 ]; then
    note "plan: $node_home untouched — re-run without --plan to apply"
  else
    note "installed depot-node '$node_id' in $node_home"
    note "start:  $node_home/run.sh"
    note "remove: sh apps/node/install.sh uninstall --id $node_id"
  fi
}

# ── uninstall ───────────────────────────────────────────────────────────────

uninstall_node() {
  check_home

  pidfile="$node_home/node.pid"
  if [ -f "$pidfile" ]; then
    pid=$(cat "$pidfile" 2>/dev/null || true)
    case "$pid" in
      ''|*[!0-9]*) pid="" ;;
    esac
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      if [ "$dry" -eq 1 ]; then
        plan "kill -TERM $pid (the running node, from $pidfile)"
      else
        kill -TERM "$pid" 2>/dev/null || true
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
          die "node $pid did not exit after SIGTERM"
        fi
      fi
    fi
  fi

  if [ "$keep_data" -eq 1 ]; then
    for f in "$node_home/bin/depot-node" "$node_home/run.sh" \
             "$node_home/depot-node.env" "$node_home/node.pid"; do
      [ -e "$f" ] || continue
      if [ "$dry" -eq 1 ]; then
        plan "rm -f $f"
      else
        rm -f "$f"
      fi
    done
    if [ "$dry" -eq 1 ]; then
      plan "keep $node_home (data dirs retained)"
    else
      note "removed depot-node '$node_id' from $node_home (data kept)"
    fi
  else
    if [ -d "$node_home" ]; then
      if [ "$dry" -eq 1 ]; then
        plan "rm -rf $node_home"
      else
        rm -rf "$node_home"
        note "removed depot-node '$node_id' and $node_home"
      fi
    fi
  fi
}

# ── dispatch ────────────────────────────────────────────────────────────────

case "$cmd" in
  install)
    resolve_home
    install_node
    ;;
  uninstall)
    if [ -n "$node_id" ]; then
      check_id
      resolve_home
    fi
    uninstall_node
    ;;
  *)
    die "unknown command '$cmd' (expected install or uninstall)"
    ;;
esac
