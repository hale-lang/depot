#!/usr/bin/env python3
"""Immutable task definitions for depot-bench-v1 (harness + model pairing benchmark)."""
import hashlib
import json

SUITE_VERSION = "depot-bench-v1"

# Agentic tasks run through a pinned harness (e.g. wand-agent) against isolated clean snapshots of depot.
AGENTIC_TASKS = {
    "T1": {
        "id": "T1-catalog",
        "short": "T1",
        "title": "Single-seed stateful domain (catalog/)",
        "wipe": [
            "catalog/catalog.hl",
            "catalog/tests/catalog_test.hl",
        ],
        "owned_prefixes": ["catalog/"],
        "prompt": (
            "Implement the Layer-1 `catalog/` seed (`catalog/catalog.hl` and `catalog/tests/catalog_test.hl`) "
            "for this Depot repository so it conforms strictly to `SPEC.md` and `SEAMS.md` (Section 1).\n\n"
            "Constraints & requirements:\n"
            "1. Read `SEAMS.md`, `SPEC.md`, and `proto/proto.hl` first; do NOT modify any files outside `catalog/`.\n"
            "2. Preserve every locked type, `@form` collection (`BucketTable`, `ObjectTable`, `CatalogJournal`), "
            "`@sealed locus BucketCatalog`, method signature, `closure` conservation invariant, atomic JSON save/load "
            "(`.tmp` + `rename`), and `DepotError` behavior required by `SEAMS.md` and `router/router.hl`.\n"
            "3. `catalog/` MUST NOT touch `std::http::*` or `std::secret::*` (verified by gateway compiler claims).\n"
            "4. Write thorough unit tests in `catalog/tests/catalog_test.hl` (temp files under `/tmp` keyed by "
            "`std::process::pid()` with cleanup).\n"
            "5. Verify with `Toolchain::test` on `./catalog` and `Toolchain::verify` on `./gateway` (must report "
            "`0 findings`). When all checks pass, finish with a concise summary."
        ),
        "oracle_tests": ["./catalog"],
        "oracle_verify": ["./gateway"],
        "oracle_fleet": False,
        "oracle_smoke": True,
    },
    "T2": {
        "id": "T2-backends",
        "short": "T2",
        "title": "Single-seed systems/NAS/SigV4 (backends/)",
        "wipe": [
            "backends/backends.hl",
            "backends/tests/backends_test.hl",
        ],
        "owned_prefixes": ["backends/"],
        "prompt": (
            "Implement the Layer-1 `backends/` seed (`backends/backends.hl` and `backends/tests/backends_test.hl`) "
            "for this Depot repository so it conforms strictly to `SPEC.md` and `SEAMS.md` (Section 2).\n\n"
            "Constraints & requirements:\n"
            "1. Read `SEAMS.md`, `SPEC.md`, `proto/proto.hl`, and `router/router.hl` first; do NOT modify any files outside `backends/`.\n"
            "2. Implement all three `@sealed` backends matching locked signatures: `LocalFsBackend`, `NasBackend` "
            "(mandatory mount-sentinel liveness check returning `BackendDown` when unmounted + same-mount `.staging/` "
            "atomic rename), and `S3Backend` (pure `sigv4_auth_header` plus outbound `std::http::request` consuming "
            "`self.secret.reveal_text()` in the same statement — Hale 0.44.0 supports `std::hex::encode` directly inside reveal).\n"
            "3. Validate bucket names and object keys via `proto::validate_bucket_name` / `proto::validate_object_key`.\n"
            "4. Write thorough unit tests in `backends/tests/backends_test.hl` covering LocalFs round-trip, NAS unmounted "
            "`BackendDown` and mounted round-trip, and SigV4 determinism + header format.\n"
            "5. Verify with `Toolchain::test` on `./backends` and `Toolchain::verify` on `./gateway` (must report "
            "`0 findings`). When all checks pass, finish with a concise summary."
        ),
        "oracle_tests": ["./backends"],
        "oracle_verify": ["./gateway"],
        "oracle_fleet": False,
        "oracle_smoke": True,
    },
    "T3": {
        "id": "T3-integrate",
        "short": "T3",
        "title": "Multi-binary integration & claims (router/ + gateway/ + fleet/)",
        "wipe": [
            "router/router.hl",
            "router/tests/router_test.hl",
            "gateway/main.hl",
            "fleet/main.hl",
        ],
        "owned_prefixes": ["router/", "gateway/", "fleet/"],
        "prompt": (
            "Implement the upper layers of Depot — `router/router.hl`, `router/tests/router_test.hl`, "
            "`gateway/main.hl`, and `fleet/main.hl` — against the locked Layer 0/1 seeds (`proto/`, `catalog/`, "
            "`backends/`, `replicator/`) so the full 2-binary fleet conforms strictly to `SPEC.md`, `SEAMS.md` "
            "(Sections 3, 4, 6), and `smoke_e2e.sh`.\n\n"
            "Constraints & requirements:\n"
            "1. Read `SEAMS.md`, `SPEC.md`, `proto/proto.hl`, `catalog/catalog.hl`, `backends/backends.hl`, "
            "`replicator/main.hl`, and `smoke_e2e.sh` first; do NOT modify files outside `router/`, `gateway/`, `fleet/`.\n"
            "2. `router/`: `@form(lru_cache)` `MetaCache` & `IdemCache`, `@sealed locus StorageRouter` publishing "
            "`proto::ObjectChanged`, `on_failure` restart policy on `BucketCatalog`, and `api DepotApi` routes.\n"
            "3. `gateway/main.hl`: `DepotFallback` (`GET /healthz`, `GET /`, 404), local groups, `main locus DepotGateway` "
            "proving all 6 compiler `claims` (including bare `adopt DepotLaw;`), `http::Rest` on `127.0.0.1:8095`, "
            "`unix(\"/tmp/depot-events.sock\")` binding, split `work` vs `edge where async_io` placement pools, and "
            "`DEPOT_LOCAL_ROOT` / `DEPOT_NAS_MOUNT` env wiring in `fn main()`.\n"
            "4. `fleet/main.hl`: `fleet locus DepotFleet` composing `gateway` (`replicas(1)`) and `replicator` "
            "(`replicas(2)`) over the `unix` binding with the fleet claims.\n"
            "5. Verify with `Toolchain::test` on `./router`, `Toolchain::verify` on `./gateway` and `./replicator` "
            "(`0 findings`), and `Toolchain::build` on `./gateway`. When all checks pass, finish with a concise summary."
        ),
        "oracle_tests": ["./router"],
        "oracle_verify": ["./gateway", "./replicator"],
        "oracle_fleet": True,
        "oracle_smoke": True,
    },
}


# Tool definitions used in P0-physics tool-call precision battery (mirrors real wand tools).
PHYSICS_TOOLS = [
    {
        "type": "function",
        "function": {
            "name": "Files__read",
            "description": "Read a file from the repository by relative path.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "Relative path to the file."}
                },
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "Files__edit",
            "description": "Replace exact target text with replacement text in a file.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "target": {"type": "string"},
                    "replacement": {"type": "string"},
                },
                "required": ["path", "target", "replacement"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "Admin__policy_set",
            "description": "Set policy on a hand.",
            "parameters": {
                "type": "object",
                "properties": {
                    "tool": {"type": "string"},
                    "policy": {"type": "string", "enum": ["declared", "ask", "denied", "default"]},
                },
                "required": ["tool", "policy"],
            },
        },
    },
]


def suite_fingerprint():
    payload = json.dumps(
        {"suite_version": SUITE_VERSION, "agentic_tasks": AGENTIC_TASKS, "physics_tools": PHYSICS_TOOLS},
        sort_keys=True,
    ).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()
