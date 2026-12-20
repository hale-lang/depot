# syntax=docker/dockerfile:1
# Depot — multi-stage image for the depot gateway and storage node.
#
#   builder  ubuntu:24.04 + the released Hale toolchain (v0.53.0, pinned by
#            ARG HALE_VERSION and verified against the release .sha256),
#            fetches the manifest's git deps and builds both binaries.
#   runtime  slim ubuntu:24.04 with the two binaries, the static UI, and a
#            non-root user. No build tooling, no sources, no secrets.
#
# Build:   docker build -t depot:dev .
# Run:     see docker-compose.yml (gateway + node-1 + node-2 + broker profile).

ARG HALE_VERSION=v0.53.0

# ── builder ──────────────────────────────────────────────────────────────────
FROM ubuntu:24.04 AS builder

ARG HALE_VERSION

ENV DEBIAN_FRONTEND=noninteractive

# clang + binutils: `hale build` compiles its runtime arena with clang and links
# with the system toolchain. Nothing from this stage reaches the runtime image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends binutils ca-certificates clang curl git libssl-dev zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

# Install the released Hale Linux toolchain for this image's architecture and
# verify it against the release's published sha256 before it is used.
RUN set -eu \
 && hale_arch="$(dpkg --print-architecture)" \
 && case "$hale_arch" in amd64) arch=x86_64 ;; arm64) arch=aarch64 ;; \
      *) echo "unsupported architecture: $hale_arch" >&2; exit 1 ;; esac \
 && asset="hale-${HALE_VERSION}-${arch}-unknown-linux-gnu.tar.gz" \
 && base="https://github.com/hale-lang/hale/releases/download/${HALE_VERSION}" \
 && curl -fsSL -o "/tmp/${asset}" "${base}/${asset}" \
 && curl -fsSL -o "/tmp/${asset}.sha256" "${base}/${asset}.sha256" \
 && (cd /tmp && sha256sum -c "${asset}.sha256") \
 && mkdir -p /opt/hale \
 && tar -xzf "/tmp/${asset}" -C /opt/hale \
 && rm -f "/tmp/${asset}" "/tmp/${asset}.sha256" \
 && ln -s /opt/hale/hale /usr/local/bin/hale \
 && hale --version

WORKDIR /src

# Sources only: .dockerignore keeps the local build outputs and vendor/ out.
COPY . .

# Manifest deps (vendor/) come from the pinned revs in hale.toml/hale.lock.
RUN hale fetch

# `portable` targets an unknown machine — the image may run on a different CPU
# than the one it was built on.
RUN hale build ./apps/gateway --target-cpu portable -o /out/gateway \
 && hale build ./apps/node --target-cpu portable -o /out/node \
 && test -x /out/gateway && test -x /out/node

# ── runtime ──────────────────────────────────────────────────────────────────
FROM ubuntu:24.04 AS runtime

ENV DEBIAN_FRONTEND=noninteractive

# curl is for the compose healthchecks; libssl3 is what the built binaries' TLS
# runtime links against. Nothing else is needed at runtime.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl libssl3 zlib1g \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home-dir /var/lib/depot --create-home depot \
 && mkdir -p /app/bin /app/ui /data/local /data/mnt /var/lib/depot \
 && chown -R depot:depot /app /data /var/lib/depot

COPY --from=builder /out/gateway /app/bin/gateway
COPY --from=builder /out/node /app/bin/node
COPY --from=builder /src/ui/ /app/ui/

WORKDIR /app
USER depot

# The image is inert on its own: docker-compose.yml (or a Habitat organism)
# supplies the command. `--help` on both binaries exits 0 and lists the flags.
ENTRYPOINT ["/app/bin/gateway"]
CMD ["--help"]
