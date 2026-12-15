#!/usr/bin/env python3
"""Controlled (harness, model) pairing benchmark runner for depot-bench-v1."""
import argparse
import datetime
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

BENCH_ROOT = os.path.dirname(os.path.abspath(__file__))
DEPOT_ROOT = os.path.dirname(BENCH_ROOT)
PINNED_ROOT = os.path.join(BENCH_ROOT, "pinned")
WORK_ROOT = os.path.join(BENCH_ROOT, ".work")
RESULTS_ROOT = os.path.join(BENCH_ROOT, "results")

sys.path.insert(0, BENCH_ROOT)
import tasks  # noqa: E402

DEFAULT_VOICE_URL = os.environ.get("VOICE_URL", "http://127.0.0.1:8080")
DEFAULT_KEY_PATH = os.environ.get("VOICE_KEY_PATH", os.path.expanduser("~/.cache/hale/vault/voice-key"))
DEFAULT_ADMIN_HEADER = os.environ.get("VOICE_ADMIN_HEADER", "")


def utc_now():
    return datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")


def read_secret_line(path):
    if not path or not os.path.exists(path):
        return ""
    with open(path, "r") as f:
        return f.read().strip()


def read_admin_bearer(header_path):
    """Extract Authorization header value from a curl -H file without ever printing it."""
    if os.environ.get("VOICE_ADMIN_TOKEN"):
        return "Bearer " + os.environ["VOICE_ADMIN_TOKEN"].strip()
    if not header_path or not os.path.exists(header_path):
        return ""
    with open(header_path, "r") as f:
        for line in f:
            line = line.strip()
            if line.lower().startswith("authorization:"):
                return line.split(":", 1)[1].strip()
    return ""


def http_json(url, auth_header, timeout=15):
    headers = {"Accept": "application/json"}
    if auth_header:
        headers["Authorization"] = auth_header
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def collect_voice_model_metadata(voice_url, model_alias, admin_header_path, key_path):
    """Query voice to fingerprint the exact recipe, variant, runtime, and nodes behind `model_alias`."""
    meta = {
        "gateway": voice_url,
        "alias": model_alias,
        "catalog_model": model_alias,
        "recipe": "",
        "variant": "",
        "runtime": "",
        "nodes": [],
        "cache_tokens": None,
        "reserved_bytes": None,
        "hardware": {},
        "all_placements": [],
    }
    admin_auth = read_admin_bearer(admin_header_path)
    if not admin_auth:
        # Fallback: check caller /v1/models with project key
        key = read_secret_line(key_path)
        if key:
            try:
                m = http_json(voice_url.rstrip("/") + "/v1/models", "Bearer " + key)
                meta["visible_models"] = [x.get("id") for x in m.get("data", [])]
            except Exception as e:
                meta["metadata_error"] = str(e)
        return meta

    base = voice_url.rstrip("/")
    try:
        projects = http_json(base + "/admin/v1/projects", admin_auth).get("data", [])
        # Resolve alias from wand project (or any project mapping this alias)
        resolved = model_alias
        for pr in projects:
            if pr.get("id") == "wand":
                for al in pr.get("resolved_aliases", []) or []:
                    if (al.get("name") == model_alias or al.get("alias") == model_alias) and al.get("model"):
                        resolved = al["model"]
                        break
                for al in pr.get("aliases", []) or []:
                    if isinstance(al, dict) and al.get("name") == model_alias and al.get("model"):
                        resolved = al["model"]
                        break
        meta["catalog_model"] = resolved

        placements = http_json(base + "/admin/v1/placements", admin_auth).get("data", [])
        for pl in placements:
            summary = {
                "id": pl.get("id"),
                "model": pl.get("model"),
                "recipe": pl.get("recipe"),
                "variant": pl.get("variant"),
                "runtime": pl.get("runtime"),
                "nodes": pl.get("nodes", []),
                "cache_tokens": pl.get("cache_tokens"),
            }
            meta["all_placements"].append(summary)
            if pl.get("model") == resolved or pl.get("id") == resolved:
                meta["recipe"] = pl.get("recipe", "")
                meta["variant"] = pl.get("variant", "")
                meta["runtime"] = pl.get("runtime", "")
                meta["nodes"] = pl.get("nodes", [])
                meta["cache_tokens"] = pl.get("cache_tokens")
                meta["reserved_bytes"] = pl.get("reserved_bytes")

        nodes = http_json(base + "/admin/v1/nodes", admin_auth).get("data", [])
        for nd in nodes:
            nid = nd.get("id")
            if nid in meta["nodes"]:
                caps = nd.get("capabilities") or {}
                hw = caps.get("hardware") or {}
                meta["hardware"][nid] = {
                    "platform": hw.get("platform"),
                    "memory_bytes": hw.get("memory_bytes"),
                    "accelerators": hw.get("accelerators", []),
                }
    except Exception as e:
        meta["metadata_error"] = str(e)
    return meta


def stream_chat_completion(voice_url, api_key, payload, timeout=180):
    """Send streaming /v1/chat/completions request; return timing, text, reasoning, tool_calls, usage."""
    url = voice_url.rstrip("/") + "/v1/chat/completions"
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            "Authorization": "Bearer " + api_key,
        },
        method="POST",
    )
    t0 = time.monotonic()
    ttft = None
    content_parts = []
    reasoning_parts = []
    tool_calls_map = {}
    finish_reason = ""
    usage = {}
    served = {}

    with urllib.request.urlopen(req, timeout=timeout) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line or not line.startswith("data:"):
                continue
            data_str = line[5:].strip()
            if data_str == "[DONE]":
                break
            try:
                obj = json.loads(data_str)
            except Exception:
                continue
            if obj.get("usage"):
                usage = obj["usage"]
            if isinstance(obj.get("voice"), dict) and obj["voice"].get("served"):
                served = obj["voice"]["served"]
            choices = obj.get("choices") or []
            if not choices:
                continue
            ch = choices[0]
            if ch.get("finish_reason"):
                finish_reason = ch["finish_reason"]
            delta = ch.get("delta") or {}
            c = delta.get("content")
            rc = delta.get("reasoning_content") or delta.get("reasoning")
            tc = delta.get("tool_calls")
            if (c or rc or tc) and ttft is None:
                ttft = time.monotonic() - t0
            if c:
                content_parts.append(c)
            if rc:
                reasoning_parts.append(rc)
            if tc:
                for item in tc:
                    idx = item.get("index", 0)
                    entry = tool_calls_map.setdefault(
                        idx, {"id": "", "type": "function", "function": {"name": "", "arguments": ""}}
                    )
                    if item.get("id"):
                        entry["id"] = item["id"]
                    fn = item.get("function") or {}
                    if fn.get("name"):
                        entry["function"]["name"] += fn["name"]
                    if fn.get("arguments"):
                        entry["function"]["arguments"] += fn["arguments"]

    total_s = time.monotonic() - t0
    if ttft is None:
        ttft = total_s
    decode_s = max(0.001, total_s - ttft)
    comp_tok = usage.get("completion_tokens") or 0
    prompt_tok = usage.get("prompt_tokens") or 0
    ordered_tcs = [tool_calls_map[k] for k in sorted(tool_calls_map.keys())]
    return {
        "ttft_ms": round(ttft * 1000.0, 1),
        "total_ms": round(total_s * 1000.0, 1),
        "prompt_tokens": prompt_tok,
        "completion_tokens": comp_tok,
        "prefill_tok_s": round(prompt_tok / max(0.001, ttft), 1) if prompt_tok else 0.0,
        "decode_tok_s": round(comp_tok / decode_s, 2) if comp_tok else 0.0,
        "effective_tok_s": round(comp_tok / max(0.001, total_s), 2) if comp_tok else 0.0,
        "finish_reason": finish_reason,
        "content": "".join(content_parts),
        "reasoning": "".join(reasoning_parts),
        "tool_calls": ordered_tcs,
        "served": served,
    }


def read_depot_text(rel_path):
    with open(os.path.join(DEPOT_ROOT, rel_path), "r") as f:
        return f.read()


def run_p0_physics(voice_url, api_key, model_alias, hale_wrapper, hat_text):
    """Run direct-API speed/context scaling + 6-item tool-call & 1-shot Hale precision battery."""
    print("[P0] Running direct-API model physics & tool-call battery against '{}'...".format(model_alias), flush=True)
    speed_results = {}

    spec_md = read_depot_text("SPEC.md")
    seams_md = read_depot_text("SEAMS.md")
    proto_hl = read_depot_text("proto/proto.hl")
    catalog_hl = read_depot_text("catalog/catalog.hl")
    backends_hl = read_depot_text("backends/backends.hl")

    speed_cases = [
        (
            "short",
            "You are a concise systems engineer.",
            "In 6 bullet points, explain why a content-addressed blob store simplifies atomic staging, deduplication, and integrity checks.",
            384,
        ),
        (
            "medium",
            "You are a Hale architect reviewing repository contracts. Be concise and exact.",
            "Read these Depot files and list every locked method on `BucketCatalog` and every variant of `DepotError`.\n\n"
            "=== SPEC.md ===\n" + spec_md + "\n\n=== SEAMS.md ===\n" + seams_md + "\n\n=== proto/proto.hl ===\n" + proto_hl,
            512,
        ),
        (
            "long",
            "You are a Hale architect auditing error handling across seeds. Be concise and exact.",
            "Audit every `BackendDown`, `QuotaExceeded`, and `Conflict` path across these files, naming exact function names.\n\n"
            "=== SPEC.md ===\n" + spec_md + "\n\n=== SEAMS.md ===\n" + seams_md
            + "\n\n=== proto/proto.hl ===\n" + proto_hl
            + "\n\n=== catalog/catalog.hl ===\n" + catalog_hl
            + "\n\n=== backends/backends.hl ===\n" + backends_hl,
            512,
        ),
    ]

    for tier, sys_p, user_p, max_tok in speed_cases:
        payload = {
            "model": model_alias,
            "stream": True,
            "stream_options": {"include_usage": True},
            "temperature": 0.0,
            "max_tokens": max_tok,
            "messages": [
                {"role": "system", "content": sys_p},
                {"role": "user", "content": user_p},
            ],
        }
        try:
            r = stream_chat_completion(voice_url, api_key, payload, timeout=180)
            speed_results[tier] = {
                "ttft_ms": r["ttft_ms"],
                "total_ms": r["total_ms"],
                "prompt_tokens": r["prompt_tokens"],
                "completion_tokens": r["completion_tokens"],
                "prefill_tok_s": r["prefill_tok_s"],
                "decode_tok_s": r["decode_tok_s"],
                "effective_tok_s": r["effective_tok_s"],
                "finish_reason": r["finish_reason"],
                "served": r["served"],
            }
            print(
                "  [P0/{}] in={} out={} TTFT={}ms prefill={} tok/s decode={} tok/s finish={}".format(
                    tier, r["prompt_tokens"], r["completion_tokens"], r["ttft_ms"],
                    r["prefill_tok_s"], r["decode_tok_s"], r["finish_reason"]
                ),
                flush=True,
            )
        except Exception as e:
            speed_results[tier] = {"error": str(e)}
            print("  [P0/{}] ERROR: {}".format(tier, e), flush=True)

    # Tool-call & 1-shot Hale battery (6 deterministic checks)
    checks = []

    def call_with_tools(user_msg, max_tok=512):
        return stream_chat_completion(
            voice_url,
            api_key,
            {
                "model": model_alias,
                "stream": True,
                "stream_options": {"include_usage": True},
                "temperature": 0.0,
                "max_tokens": max_tok,
                "tools": tasks.PHYSICS_TOOLS,
                "messages": [
                    {"role": "system", "content": "You are an accurate coding agent. Use tools when asked; obey exact paths and strings."},
                    {"role": "user", "content": user_msg},
                ],
            },
            timeout=120,
        )

    def parse_tc_args(tc):
        raw = (tc.get("function") or {}).get("arguments", "")
        try:
            return json.loads(raw), None
        except Exception as e:
            return None, str(e)

    # 1. Single exact read
    try:
        r = call_with_tools("Read the file `proto/proto.hl` using Files__read.")
        tcs = r["tool_calls"]
        ok = False
        detail = "calls={}".format(len(tcs))
        if len(tcs) == 1 and tcs[0]["function"]["name"] == "Files__read":
            args, err = parse_tc_args(tcs[0])
            if not err and args.get("path") == "proto/proto.hl":
                ok = True
            detail = "args={} err={}".format(args, err)
        checks.append({"name": "tc_single_read", "passed": ok, "detail": detail})
    except Exception as e:
        checks.append({"name": "tc_single_read", "passed": False, "detail": str(e)})

    # 2. Parallel 3 reads in one turn
    try:
        r = call_with_tools(
            "In a single turn with parallel tool calls, call `Files__read` on all three files: "
            "`SPEC.md`, `SEAMS.md`, and `proto/proto.hl`."
        )
        tcs = r["tool_calls"]
        got_paths = set()
        for tc in tcs:
            if tc["function"]["name"] == "Files__read":
                args, err = parse_tc_args(tc)
                if not err and isinstance(args, dict) and args.get("path"):
                    got_paths.add(args["path"])
        ok = {"SPEC.md", "SEAMS.md", "proto/proto.hl"}.issubset(got_paths)
        checks.append({"name": "tc_parallel_3", "passed": ok, "detail": "paths={}".format(sorted(got_paths))})
    except Exception as e:
        checks.append({"name": "tc_parallel_3", "passed": False, "detail": str(e)})

    # 3. Exact JSON string escaping in Files__edit
    want_target = 'body: r#"{"ok":true,"service":"depot"}"#,'
    want_repl = 'body: r#"{"ok":true,"service":"depot","v":2}"#,'
    try:
        r = call_with_tools(
            "Call `Files__edit` on `gateway/main.hl` with exact target:\n"
            + want_target
            + "\nand exact replacement:\n"
            + want_repl
        )
        tcs = r["tool_calls"]
        ok = False
        detail = "calls={}".format(len(tcs))
        if len(tcs) >= 1 and tcs[0]["function"]["name"] == "Files__edit":
            args, err = parse_tc_args(tcs[0])
            if (
                not err
                and isinstance(args, dict)
                and args.get("path") == "gateway/main.hl"
                and (args.get("target") or "").strip() == want_target
                and (args.get("replacement") or "").strip() == want_repl
            ):
                ok = True
            detail = "err={} path={}".format(err, (args or {}).get("path"))
        checks.append({"name": "tc_exact_escape", "passed": ok, "detail": detail})
    except Exception as e:
        checks.append({"name": "tc_exact_escape", "passed": False, "detail": str(e)})

    # 4. Strict enum parameter adherence
    try:
        r = call_with_tools("Use `Admin__policy_set` to set tool `Ops::exec` to policy `ask`.")
        tcs = r["tool_calls"]
        ok = False
        detail = "calls={}".format(len(tcs))
        if len(tcs) == 1 and tcs[0]["function"]["name"] == "Admin__policy_set":
            args, err = parse_tc_args(tcs[0])
            if not err and args.get("tool") == "Ops::exec" and args.get("policy") == "ask":
                ok = True
            detail = "args={} err={}".format(args, err)
        checks.append({"name": "tc_enum_policy", "passed": ok, "detail": detail})
    except Exception as e:
        checks.append({"name": "tc_enum_policy", "passed": False, "detail": str(e)})

    # 5. No-tool discipline
    try:
        r = call_with_tools("Without calling any tools, reply with the exact product of 17 * 23.")
        ok = len(r["tool_calls"]) == 0 and "391" in (r["content"] or "")
        checks.append({
            "name": "tc_no_tool",
            "passed": ok,
            "detail": "calls={} content={}".format(len(r["tool_calls"]), repr((r["content"] or "")[:60])),
        })
    except Exception as e:
        checks.append({"name": "tc_no_tool", "passed": False, "detail": str(e)})

    # 6. Cold-start 1-shot Hale 0.44.0 verify + run (with pinned hale hat!)
    try:
        r = stream_chat_completion(
            voice_url,
            api_key,
            {
                "model": model_alias,
                "stream": True,
                "stream_options": {"include_usage": True},
                "temperature": 0.0,
                "max_tokens": 8192,
                "messages": [
                    {"role": "system", "content": hat_text or "You are an expert Hale programmer."},
                    {
                        "role": "user",
                        "content": (
                            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
                            "1. `type Entry { id: String = \"\"; weight: Int = 0; }`\n"
                            "2. `@form(ring_buffer, cap = 4) locus EntryRing { capacity { pool items of Entry; } }`\n"
                            "3. `@sealed locus Recorder` holding `ring: EntryRing = EntryRing { };` and `total: Int = 0;` "
                            "with a method `fn record(id: String, weight: Int) -> Int fallible(String)` that fails if `weight < 0`, "
                            "else pushes into `self.ring`, adds to `self.total`, and returns `self.total`.\n"
                            "4. `fn main()` that constructs `Recorder`, records two valid entries (weights 10 and 15), verifies a negative "
                            "weight fails, and prints `PASS 25` if everything holds (else prints `FAIL`).\n"
                            "The file must pass `hale verify` with 0 findings and `hale run`."
                        ),
                    },
                ],
            },
            timeout=180,
        )
        m = re.search(r"```(?:hale)?\s*\n(.*?)```", r["content"] or "", re.S)
        code = m.group(1) if m else ""
        ok = False
        detail = "no code block (finish={} out={})".format(r["finish_reason"], r["completion_tokens"])
        if code:
            with tempfile.TemporaryDirectory(prefix="depot-p0-hale-") as td:
                hl_path = os.path.join(td, "oneshot.hl")
                with open(hl_path, "w") as f:
                    f.write(code)
                v_res = subprocess.run([hale_wrapper, "verify", hl_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                v_out = (v_res.stdout + v_res.stderr).decode("utf-8", errors="replace").strip()
                if v_res.returncode == 0 and "0 findings" in v_out:
                    r_res = subprocess.run([hale_wrapper, "run", hl_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    r_out = (r_res.stdout + r_res.stderr).decode("utf-8", errors="replace").strip()
                    ok = r_res.returncode == 0 and "PASS 25" in r_out
                    detail = "verify=ok run_rc={} out={}".format(r_res.returncode, r_out[:100])
                else:
                    detail = "verify_rc={} out={}".format(v_res.returncode, v_out[:160])
        checks.append({"name": "tc_hale_oneshot_verify", "passed": ok, "detail": detail})
    except Exception as e:
        checks.append({"name": "tc_hale_oneshot_verify", "passed": False, "detail": str(e)})

    passed = sum(1 for c in checks if c["passed"])
    print("  [P0/battery] {}/{} passed".format(passed, len(checks)), flush=True)
    for c in checks:
        print("    {} {}: {}".format("OK  " if c["passed"] else "FAIL", c["name"], c["detail"]), flush=True)
    return {"speed": speed_results, "tool_battery": {"passed": passed, "total": len(checks), "checks": checks}}


def prepare_clean_workspace(work_dir, task_spec, pinned_manifest=None):
    """Create a clean, anti-cheat copy of depot (from pinned tarball when available) with target files wiped."""
    if os.path.exists(work_dir):
        shutil.rmtree(work_dir)
    os.makedirs(work_dir, exist_ok=True)

    snap_tar = ((pinned_manifest or {}).get("depot") or {}).get("snapshot_tar", "")
    if snap_tar and os.path.exists(snap_tar):
        with tarfile.open(snap_tar, "r") as tf:
            tf.extractall(work_dir)
        for drop in ("HANDBOOK_GAPS.md", "bench", ".wand", ".hale"):
            dp = os.path.join(work_dir, drop)
            if os.path.isdir(dp):
                shutil.rmtree(dp)
            elif os.path.exists(dp):
                os.unlink(dp)
    else:
        exclude = {".git", ".wand", ".hale", "bench", "HANDBOOK_GAPS.md"}
        for entry in os.listdir(DEPOT_ROOT):
            if entry in exclude:
                continue
            src = os.path.join(DEPOT_ROOT, entry)
            dst = os.path.join(work_dir, entry)
            if os.path.isdir(src):
                shutil.copytree(src, dst, ignore=shutil.ignore_patterns("*.log", ".hale", ".wand"))
            else:
                shutil.copy2(src, dst)

    # Remove compiled binaries if present
    for b in ("gateway/gateway", "replicator/replicator"):
        p = os.path.join(work_dir, b)
        if os.path.exists(p):
            os.unlink(p)

    # Wipe target files for the task
    for rel in task_spec["wipe"]:
        p = os.path.join(work_dir, rel)
        if os.path.exists(p):
            os.unlink(p)

    # Fresh single-commit git repo (so git tools work, and zero reference history exists!)
    subprocess.run(["git", "init", "-q"], cwd=work_dir, check=True)
    subprocess.run(["git", "config", "user.email", "bench@depot.local"], cwd=work_dir, check=True)
    subprocess.run(["git", "config", "user.name", "depot-bench"], cwd=work_dir, check=True)
    subprocess.run(["git", "add", "-A"], cwd=work_dir, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "bench clean baseline"], cwd=work_dir, check=True)


def write_isolated_wand_config(cfg_root, voice_url, model_alias, max_rounds, think_model, quick_model, decision_model):
    wand_dir = os.path.join(cfg_root, "wand")
    os.makedirs(wand_dir, exist_ok=True)
    settings = {
        "gateway": "voice",
        "backend": "voice",
        "base": voice_url,
        "key_slot": "voice-key",
        "model": model_alias,
        "default_workflow": "bare",
        "max_tokens": 0,
        "max_rounds": max_rounds,
        "suggest_strength": 0,
        "approve": "all",
        "read_roots": "",
        "compact_at": 80,
        "parallel": 1,
        "language_layer": "auto",
        "admin_hello": "off",
        "proposals": "review",
        "resume_within": 15,
        "endpoints": {
            "voice": {
                "backend": "voice",
                "base": voice_url,
                "key_slot": "voice-key",
            }
        },
        "roles": {
            "do.standard": model_alias,
            "think.deep": model_alias,
            "think.quick": model_alias,
            "decision": model_alias,
        },
        "tools": {
            "Files::list": {"policy": "declared", "options": ""},
            "Files::read": {"policy": "declared", "options": ""},
            "Files::search": {"policy": "declared", "options": ""},
            "Files::edit": {"policy": "declared", "options": ""},
            "Files::write": {"policy": "declared", "options": ""},
            "Git::status": {"policy": "declared", "options": ""},
            "Git::diff": {"policy": "declared", "options": ""},
            "Git::commit": {"policy": "declared", "options": ""},
            "Toolchain::check": {"policy": "declared", "options": ""},
            "Toolchain::test": {"policy": "declared", "options": ""},
            "Toolchain::verify": {"policy": "declared", "options": ""},
            "Toolchain::build": {"policy": "declared", "options": ""},
            "Toolchain::doc": {"policy": "declared", "options": ""},
            "Toolchain::fmt": {"policy": "declared", "options": ""},
            "Work::done": {"policy": "declared", "options": ""},
            "Work::fail": {"policy": "declared", "options": ""},
        },
    }
    with open(os.path.join(wand_dir, "settings.json"), "w") as f:
        json.dump(settings, f, indent=2)


def spawn_wand_agent(work_dir, task_spec, pinned_manifest, args, run_id):
    """Launch pinned wand-agent headless in `work_dir` and return (proc, meta)."""
    cfg_root = os.path.join(work_dir, ".bench-cfg")
    agents_dir = os.path.join(work_dir, ".bench-agents")
    os.makedirs(agents_dir, exist_ok=True)
    write_isolated_wand_config(
        cfg_root,
        args.voice_url,
        args.model,
        args.max_rounds,
        args.think_model,
        args.quick_model,
        args.decision_model,
    )
    agent_id = "bench-{}-{}".format(task_spec["short"].lower(), int(time.time()))
    spawn_path = os.path.join(cfg_root, "spawn.json")
    spawn_cfg = {
        "has_settings": False,
        "launch": {
            "id": agent_id,
            "workspace": work_dir,
            "brief": task_spec["prompt"],
            "hat": "hale",
            "mode": "chat",
            "session": "b1",
            "agents_dir": agents_dir,
            "admin": False,
            "manage": False,
            "hale": pinned_manifest["toolchain"]["wrapper"],
        },
    }
    with open(spawn_path, "w") as f:
        json.dump(spawn_cfg, f, indent=2)

    wand_agent_bin = pinned_manifest["harness"]["binaries"]["wand-agent"]["path"]
    log_path = os.path.join(cfg_root, "agent.log")
    log_f = open(log_path, "wb")

    env = os.environ.copy()
    env["XDG_CONFIG_HOME"] = cfg_root
    # Preserve HOME and XDG_CACHE_HOME so vault key and hale binary stay reachable
    proc = subprocess.Popen(
        [wand_agent_bin, "--config", spawn_path],
        cwd=work_dir,
        env=env,
        stdout=log_f,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    return proc, {"log_file": log_f, "log_path": log_path, "jsonl": os.path.join(work_dir, ".wand", "conversations", "b1.jsonl"), "started": time.monotonic()}


def inspect_jsonl_progress(jsonl_path):
    """Inspect b1.jsonl to detect completion, round count, and status."""
    info = {
        "exists": False,
        "rows": 0,
        "run_state": "",
        "conv_state": "",
        "turn_state": "",
        "rounds": 0,
        "last_tool": "",
        "tokens_out": 0,
    }
    if not os.path.exists(jsonl_path):
        return info
    info["exists"] = True
    try:
        with open(jsonl_path, "r") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except Exception:
                    continue
                info["rows"] += 1
                k = r.get("kind")
                if k == "run":
                    st = (r.get("run") or {}).get("states") or []
                    if st:
                        info["run_state"] = st[0]
                elif k == "conversation":
                    c = r.get("conversation") or {}
                    info["conv_state"] = c.get("state", "")
                elif k == "turn":
                    t = r.get("turn") or {}
                    if (t.get("n") or 0) >= 1:
                        info["turn_state"] = t.get("state", "")
                        info["tokens_out"] = t.get("tokens_out") or info["tokens_out"]
                elif k == "event":
                    ev = r.get("event") or {}
                    if ev.get("kind") == "model" and ev.get("thread") == "main":
                        if "answered" in (ev.get("status") or "") or "ok" in (ev.get("status") or ""):
                            info["rounds"] += 1
                    elif ev.get("kind") == "call" and ev.get("thread") == "main":
                        info["last_tool"] = ev.get("label", "")
    except Exception:
        pass
    return info


def stop_agent(proc, log_f):
    try:
        if proc.poll() is None:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                proc.wait(timeout=5)
    except Exception:
        pass
    try:
        log_f.close()
    except Exception:
        pass


def wait_for_agents(entries, timeout_s):
    """Wait for one or more (tag, proc, meta) agents to settle or time out."""
    done_map = {}
    idle_since = {}
    last_print = 0.0
    t_start = time.monotonic()

    while len(done_map) < len(entries):
        now = time.monotonic()
        for tag, proc, meta in entries:
            if tag in done_map:
                continue
            elapsed = now - meta["started"]
            prog = inspect_jsonl_progress(meta["jsonl"])
            rc = proc.poll()
            if prog["run_state"] in ("done", "failed"):
                time.sleep(2.0)  # allow final jsonl flush
                done_map[tag] = {"reason": "run_" + prog["run_state"], "wall_seconds": round(time.monotonic() - meta["started"], 2)}
                stop_agent(proc, meta["log_file"])
                print("  [{}] finished ({}) in {:.1f}s (rounds~{})".format(
                    tag, done_map[tag]["reason"], done_map[tag]["wall_seconds"], prog["rounds"]
                ), flush=True)
            elif prog["turn_state"] in ("done", "failed", "cancelled") and prog["conv_state"] == "idle":
                if tag not in idle_since:
                    idle_since[tag] = now
                elif now - idle_since[tag] >= 6.0:
                    done_map[tag] = {"reason": "turn_" + prog["turn_state"], "wall_seconds": round(now - meta["started"], 2)}
                    stop_agent(proc, meta["log_file"])
                    print("  [{}] settled ({}) in {:.1f}s".format(tag, done_map[tag]["reason"], done_map[tag]["wall_seconds"]), flush=True)
            else:
                idle_since.pop(tag, None)

            if tag not in done_map and rc is not None:
                done_map[tag] = {"reason": "exited_rc_{}".format(rc), "wall_seconds": round(elapsed, 2)}
                stop_agent(proc, meta["log_file"])
                print("  [{}] exited early rc={} after {:.1f}s".format(tag, rc, elapsed), flush=True)

            if tag not in done_map and elapsed >= timeout_s:
                done_map[tag] = {"reason": "timeout", "wall_seconds": round(elapsed, 2)}
                stop_agent(proc, meta["log_file"])
                print("  [{}] TIMEOUT after {:.1f}s".format(tag, elapsed), flush=True)

        if len(done_map) < len(entries) and (now - last_print) >= 25.0:
            last_print = now
            parts = []
            for tag, _, meta in entries:
                if tag in done_map:
                    parts.append("{}=DONE".format(tag))
                else:
                    p = inspect_jsonl_progress(meta["jsonl"])
                    parts.append("{}({:.0f}s r={} st={} last={})".format(
                        tag, now - meta["started"], p["rounds"], p["run_state"] or p["conv_state"] or "boot", p["last_tool"][:24]
                    ))
            print("  [progress {:.0f}s] ".format(now - t_start) + " | ".join(parts), flush=True)

        if len(done_map) < len(entries):
            time.sleep(2.0)

    return done_map


def parse_ts_seconds(iso_str):
    if not iso_str:
        return None
    # Handle fractional seconds + Z in Python 3.9
    s = iso_str.rstrip("Z")
    if "." in s:
        head, frac = s.split(".", 1)
        frac = (frac + "000000")[:6]
        s = head + "." + frac
        fmt = "%Y-%m-%dT%H:%M:%S.%f"
    else:
        fmt = "%Y-%m-%dT%H:%M:%S"
    try:
        dt = datetime.datetime.strptime(s, fmt)
        return (dt - datetime.datetime(1970, 1, 1)).total_seconds()
    except Exception:
        return None


def parse_wand_telemetry(work_dir, task_spec, finish_info):
    """Extract deep telemetry from .wand/conversations/b1.jsonl and .wand/calls/b1/*.json."""
    jsonl_path = os.path.join(work_dir, ".wand", "conversations", "b1.jsonl")
    calls_dir = os.path.join(work_dir, ".wand", "calls", "b1")

    t = {
        "finish_reason": finish_info["reason"],
        "wall_seconds": finish_info["wall_seconds"],
        "run_state": "",
        "work_done_clean": False,
        "rounds": 0,
        "tokens_in": 0,
        "tokens_out": 0,
        "model_seconds": 0.0,
        "effective_tok_s": 0.0,
        "tool_calls_total": 0,
        "tool_errors_total": 0,
        "toolchain_calls": 0,
        "compile_errors": 0,
        "edit_calls": 0,
        "edit_misses": 0,
        "doc_lookups": 0,
        "empty_stops": 0,
        "loc_written": 0,
        "models_seen": {},
        "threads_seen": {},
        "single_model_verified": False,
    }

    if os.path.exists(jsonl_path):
        model_call_starts = {}
        seen_turn_totals = False
        sum_ev_in = 0
        sum_ev_out = 0
        with open(jsonl_path, "r") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except Exception:
                    continue
                k = r.get("kind")
                if k == "run":
                    st = (r.get("run") or {}).get("states") or []
                    if st:
                        t["run_state"] = st[0]
                elif k == "turn":
                    tr = r.get("turn") or {}
                    if tr.get("state") in ("done", "failed", "cancelled") and (tr.get("tokens_out") or 0) > 0:
                        t["tokens_in"] = max(t["tokens_in"], tr.get("tokens_in") or 0)
                        t["tokens_out"] = max(t["tokens_out"], tr.get("tokens_out") or 0)
                        seen_turn_totals = True
                elif k == "event":
                    ev = r.get("event") or {}
                    ek = ev.get("kind")
                    thr = ev.get("thread") or ""
                    lbl = ev.get("label") or ""
                    st = ev.get("status") or ""
                    purp = ev.get("purpose") or ""
                    if ek == "model":
                        t["threads_seen"][thr or "unknown"] = t["threads_seen"].get(thr or "unknown", 0) + 1
                        if lbl:
                            t["models_seen"][lbl] = t["models_seen"].get(lbl, 0) + 1
                    if ek == "model" and thr == "main":
                        # Parse duration from status like "ok  12s" or "answered  in=... out=..."
                        m_in = re.search(r"in=(\d+)", st)
                        m_out = re.search(r"out=(\d+)", st)
                        if m_in and m_out:
                            t["rounds"] += 1
                            sum_ev_in += int(m_in.group(1))
                            sum_ev_out += int(m_out.group(1))
                        m_sec = re.search(r"ok\s+(\d+(?:\.\d+)?)s", st)
                        if m_sec and purp in ("work", "turn", "chat", ""):
                            t["model_seconds"] += float(m_sec.group(1))
                        key = (ev.get("turn"), ev.get("seq"))
                        if "calling" in st:
                            ts = parse_ts_seconds(ev.get("at"))
                            if ts is not None:
                                model_call_starts[key] = ts
                        elif "answered" in st and key in model_call_starts:
                            ts2 = parse_ts_seconds(r.get("at") or ev.get("at"))
                            if ts2 is not None and ts2 >= model_call_starts[key]:
                                t["model_seconds"] += (ts2 - model_call_starts[key])
                    elif ek == "call" and thr == "main":
                        t["tool_calls_total"] += 1
                        if purp == "Toolchain::doc" or "Toolchain::doc" in lbl:
                            t["doc_lookups"] += 1
                    elif ek == "result" and thr == "main":
                        is_err = not st.startswith("ok")
                        det = ev.get("detail") or ""
                        if purp in ("Toolchain::check", "Toolchain::test", "Toolchain::verify", "Toolchain::build"):
                            t["toolchain_calls"] += 1
                            tc_failed = is_err
                            if not tc_failed and det:
                                try:
                                    dj = json.loads(det)
                                    if dj.get("code", 0) != 0 or dj.get("ok") is False:
                                        tc_failed = True
                                except Exception:
                                    if re.search(r'"code"\s*:\s*[1-9]\d*', det) or '"ok":false' in det:
                                        tc_failed = True
                            if tc_failed:
                                t["compile_errors"] += 1
                                t["tool_errors_total"] += 1
                        elif purp == "Files::edit":
                            t["edit_calls"] += 1
                            if is_err:
                                t["edit_misses"] += 1
                                t["tool_errors_total"] += 1
                        elif is_err:
                            t["tool_errors_total"] += 1
                        elif purp == "Work::done":
                            t["work_done_clean"] = True
        if not seen_turn_totals:
            t["tokens_in"] = sum_ev_in
            t["tokens_out"] = sum_ev_out

    # Inspect call dumps for empty stops, exact request.model purity, and backup round count
    req_models = {}
    if os.path.isdir(calls_dir):
        call_files = sorted(glob.glob(os.path.join(calls_dir, "*.json")))
        if call_files and t["rounds"] == 0:
            t["rounds"] = len(call_files)
        for cf in call_files:
            try:
                with open(cf, "r") as f:
                    cd = json.load(f)
                rm = (cd.get("request") or {}).get("model") or ""
                if rm:
                    req_models[rm] = req_models.get(rm, 0) + 1
                resp = cd.get("response") or {}
                if (
                    resp.get("finish") == "stop"
                    and not (resp.get("text") or "").strip()
                    and not (resp.get("calls") or resp.get("tool_calls"))
                ):
                    t["empty_stops"] += 1
            except Exception:
                pass
    t["request_models"] = req_models
    non_main_threads = [k for k in t["threads_seen"].keys() if k != "main"]
    t["single_model_verified"] = (
        len(req_models) == 1
        and len(non_main_threads) == 0
        and t["rounds"] > 0
    )

    if t["run_state"] == "done":
        t["work_done_clean"] = True

    denom = t["model_seconds"] if t["model_seconds"] > 1.0 else max(1.0, t["wall_seconds"])
    t["model_seconds"] = round(t["model_seconds"], 2)
    t["effective_tok_s"] = round(t["tokens_out"] / denom, 2) if t["tokens_out"] else 0.0

    # Count non-empty LOC in owned .hl files
    loc = 0
    for pref in task_spec["owned_prefixes"]:
        base_d = os.path.join(work_dir, pref)
        for root, _, files in os.walk(base_d):
            for fn in files:
                if fn.endswith(".hl"):
                    with open(os.path.join(root, fn), "r") as f:
                        loc += sum(1 for ln in f if ln.strip())
    t["loc_written"] = loc
    return t


def run_oracle(work_dir, task_spec, hale_wrapper):
    """Run objective compiler, law-verification, seam-integrity, and live HTTP E2E oracles."""
    oracle = {
        "seam_integrity": False,
        "unexpected_edits": [],
        "tests_passed": True,
        "test_details": {},
        "verify_passed": True,
        "verify_details": {},
        "fleet_passed": True,
        "build_passed": True,
        "smoke_pass": 0,
        "smoke_fail": 0,
        "smoke_total": 79,
        "smoke_passed": False,
        "all_passed": False,
    }

    # 1. Seam integrity check via git status
    st_res = subprocess.run(["git", "status", "--porcelain"], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    unexpected = []
    for raw in st_res.stdout.decode("utf-8", errors="replace").splitlines():
        if len(raw) < 4:
            continue
        path = raw[3:].strip()
        if " -> " in path:
            path = path.split(" -> ", 1)[1]
        if (
            path.startswith(".wand/")
            or path.startswith(".bench-")
            or path.startswith(".hale/")
            or path in ("gateway/gateway", "replicator/replicator")
        ):
            continue
        if not any(path.startswith(p) for p in task_spec["owned_prefixes"]):
            unexpected.append(path)
    oracle["unexpected_edits"] = unexpected
    oracle["seam_integrity"] = len(unexpected) == 0

    # 2. hale test
    for td in task_spec["oracle_tests"]:
        r = subprocess.run([hale_wrapper, "test", td], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        out = (r.stdout + r.stderr).decode("utf-8", errors="replace").strip()
        ok = r.returncode == 0
        oracle["test_details"][td] = {"ok": ok, "rc": r.returncode, "output": out[:400]}
        if not ok:
            oracle["tests_passed"] = False

    # 3. hale verify (must be 0 findings)
    for vd in task_spec["oracle_verify"]:
        r = subprocess.run([hale_wrapper, "verify", vd], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        out = (r.stdout + r.stderr).decode("utf-8", errors="replace").strip()
        ok = r.returncode == 0 and "0 findings" in out
        oracle["verify_details"][vd] = {"ok": ok, "rc": r.returncode, "output": out[:400]}
        if not ok:
            oracle["verify_passed"] = False

    # 4. hale fleet check
    if task_spec["oracle_fleet"]:
        r = subprocess.run([hale_wrapper, "fleet", "check", "./fleet"], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        out = (r.stdout + r.stderr).decode("utf-8", errors="replace").strip()
        oracle["fleet_passed"] = r.returncode == 0
        oracle["fleet_output"] = out[:400]

    # 5. hale build + smoke_e2e.sh
    if task_spec["oracle_smoke"]:
        b1 = subprocess.run([hale_wrapper, "build", "./gateway"], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        b2 = subprocess.run([hale_wrapper, "build", "./replicator"], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        oracle["build_passed"] = (b1.returncode == 0 and b2.returncode == 0)
        if not oracle["build_passed"]:
            oracle["build_output"] = ((b1.stdout + b1.stderr) + b"\n" + (b2.stdout + b2.stderr)).decode("utf-8", errors="replace")[:500]
        else:
            # Ensure clean socket before smoke_e2e.sh
            if os.path.exists("/tmp/depot-events.sock"):
                try:
                    os.unlink("/tmp/depot-events.sock")
                except Exception:
                    pass
            sr = subprocess.run(["sh", "smoke_e2e.sh"], cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
            sout = (sr.stdout + sr.stderr).decode("utf-8", errors="replace")
            m = re.search(r"(\d+)\s+passed,\s+(\d+)\s+failed", sout)
            if m:
                oracle["smoke_pass"] = int(m.group(1))
                oracle["smoke_fail"] = int(m.group(2))
                oracle["smoke_total"] = oracle["smoke_pass"] + oracle["smoke_fail"]
            else:
                # Fallback count ok / FAIL lines
                oracle["smoke_pass"] = len(re.findall(r"^\s+ok\s+", sout, re.M))
                oracle["smoke_fail"] = len(re.findall(r"^\s+FAIL\s+", sout, re.M))
            oracle["smoke_passed"] = (sr.returncode == 0 and oracle["smoke_fail"] == 0 and oracle["smoke_pass"] >= 70)
            if not oracle["smoke_passed"]:
                oracle["smoke_tail"] = sout[-600:]
    else:
        oracle["smoke_passed"] = True

    oracle["all_passed"] = (
        oracle["seam_integrity"]
        and oracle["tests_passed"]
        and oracle["verify_passed"]
        and oracle["fleet_passed"]
        and oracle["build_passed"]
        and oracle["smoke_passed"]
    )
    return oracle


def save_scorecard(path, doc):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(doc, f, indent=2, sort_keys=False)
        f.write("\n")


def render_single_summary(doc):
    h = doc["pairing"]["harness"]
    m = doc["pairing"]["model"]
    purity_all = all(
        (doc["results"].get(tid) or {}).get("telemetry", {}).get("single_model_verified", False)
        for tid in ("T1", "T2", "T3")
        if tid in doc["results"]
    )
    lines = [
        "# Pairing Scorecard: `{}`".format(doc["label"]),
        "",
        "- **Run ID:** `{}` ({})".format(doc["run_id"], doc["started_at_utc"]),
        "- **Suite:** `{}` (`{}`)".format(doc["suite_version"], doc["suite_fingerprint"][:12]),
        "- **Harness (pinned):** `{}` (`wand-agent` `{}`, workflow `{}`, `{}`, hat `{}` `{}`, depot `{}` `{}`)".format(
            h["tag"], h["wand_agent_sha256"][:12], h.get("workflow", "bare"), h["hale_version"],
            h["hat_name"], h["hat_sha256"][:12], h["depot_commit"], (h.get("depot_snapshot_sha256") or "")[:12]
        ),
        "- **Model:** `{}` -> `{}` (`{}` / `{}` on `{}` · nodes `{}`)".format(
            m["alias"], m["catalog_model"], m.get("recipe", "?"), m.get("variant", "?"),
            m.get("runtime", "?"), ",".join(m.get("nodes") or [])
        ),
        "- **Single-Model Purity:** **{}**".format("VERIFIED 100% (0 side-model calls)" if purity_all else "UNVERIFIED"),
        "",
    ]
    p0 = doc["results"].get("P0")
    if p0:
        lines.append("## P0 — Model Physics")
        lines.append("| Context | Prompt tok | Output tok | TTFT (ms) | Prefill tok/s | Decode tok/s | Finish |")
        lines.append("|---|---:|---:|---:|---:|---:|---|")
        for tier in ("short", "medium", "long"):
            s = p0.get("speed", {}).get(tier, {})
            if s and "error" not in s:
                lines.append("| `{}` | {} | {} | {} | {} | {} | `{}` |".format(
                    tier, s.get("prompt_tokens"), s.get("completion_tokens"),
                    s.get("ttft_ms"), s.get("prefill_tok_s"), s.get("decode_tok_s"), s.get("finish_reason")
                ))
        tb = p0.get("tool_battery", {})
        lines.append("")
        lines.append("- **Tool & 1-shot Hale battery:** **{}/{}** passed".format(tb.get("passed", 0), tb.get("total", 0)))
        lines.append("")

    lines.append("## Agentic Tasks (`T1`–`T3`)")
    lines.append("| Task | Pass | `smoke_e2e` | `verify` | Seam | Wall | Rounds | Compile Errs | Edit Misses | `doc` | Out Tok | Eff. tok/s | LOC |")
    lines.append("|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    tot_wall = 0.0
    tot_rounds = 0
    tot_comp = 0
    tot_tc = 0
    tot_edit_miss = 0
    tot_doc = 0
    tot_out = 0
    tot_loc = 0
    tot_smoke = 0
    tot_smoke_max = 0
    pass_cnt = 0
    task_cnt = 0
    for tid in ("T1", "T2", "T3"):
        tr = doc["results"].get(tid)
        if not tr:
            continue
        task_cnt += 1
        o = tr["oracle"]
        tm = tr["telemetry"]
        if o["all_passed"]:
            pass_cnt += 1
        tot_wall += tm["wall_seconds"]
        tot_rounds += tm["rounds"]
        tot_comp += tm["compile_errors"]
        tot_tc += tm.get("toolchain_calls", 0)
        tot_edit_miss += tm["edit_misses"]
        tot_doc += tm["doc_lookups"]
        tot_out += tm["tokens_out"]
        tot_loc += tm["loc_written"]
        tot_smoke += o["smoke_pass"]
        tot_smoke_max += o["smoke_total"]
        comp_str = "{}/{}".format(tm["compile_errors"], tm["toolchain_calls"]) if tm.get("toolchain_calls") else str(tm["compile_errors"])
        lines.append("| **{}** | {} | {}/{} | {} | {} | {:.1f}s | {} | {} | {} | {} | {:,} | {:.1f} | {} |".format(
            tid,
            "PASS" if o["all_passed"] else "FAIL",
            o["smoke_pass"], o["smoke_total"],
            "0 findings" if o["verify_passed"] else "FAIL",
            "OK" if o["seam_integrity"] else "FAIL",
            tm["wall_seconds"], tm["rounds"], comp_str, tm["edit_misses"],
            tm["doc_lookups"], tm["tokens_out"], tm["effective_tok_s"], tm["loc_written"]
        ))
    if task_cnt > 1:
        agg_tps = round(tot_out / max(1.0, tot_wall), 1)
        tot_comp_str = "{}/{}".format(tot_comp, tot_tc) if tot_tc else str(tot_comp)
        lines.append("| **Total** | **{}/{}** | **{}/{}** | **{}** | — | **{:.1f}s** | **{}** | **{}** | **{}** | **{}** | **{:,}** | **{:.1f}** | **{}** |".format(
            pass_cnt, task_cnt, tot_smoke, tot_smoke_max,
            "all 0" if pass_cnt == task_cnt else "check",
            tot_wall, tot_rounds, tot_comp_str, tot_edit_miss, tot_doc, tot_out, agg_tps, tot_loc
        ))

    t4 = doc["results"].get("T4")
    if t4:
        lines.append("")
        lines.append("## T4 — Parallel 2x Batching (`T1` || `T2`)")
        lines.append("- **Both passed:** {} · **Combined wall:** {:.1f}s · **Aggregate eff. tok/s:** {:.1f}".format(
            "YES" if t4["both_passed"] else "NO", t4["combined_wall_seconds"], t4["aggregate_tok_s"]
        ))
        for sub in ("T1", "T2"):
            s = t4["streams"][sub]
            lines.append("  - `{}`: {} (`smoke` {}/{}) · {:.1f}s · {} rounds · {} compile errs · {:.1f} tok/s".format(
                sub,
                "PASS" if s["oracle"]["all_passed"] else "FAIL",
                s["oracle"]["smoke_pass"], s["oracle"]["smoke_total"],
                s["telemetry"]["wall_seconds"], s["telemetry"]["rounds"],
                s["telemetry"]["compile_errors"], s["telemetry"]["effective_tok_s"]
            ))
    lines.append("")
    return "\n".join(lines)


def main():
    p = argparse.ArgumentParser(description="Run depot-bench-v1 (harness, model) pairing benchmark.")
    p.add_argument("--harness", required=True, help="Pinned harness tag under bench/pinned/<tag>")
    p.add_argument("--model", default="coding", help="Voice model alias for do.standard (default: coding)")
    p.add_argument("--label", required=True, help="Human-readable label for this pairing run")
    p.add_argument("--tasks", default="T1,T2,T3", help="Comma-separated subset of P0,T1,T2,T3,T4 (default: T1,T2,T3)")
    p.add_argument("--max-rounds", type=int, default=150, help="Max rounds per agentic task (default: 150)")
    p.add_argument("--timeout", type=int, default=1800, help="Per-task timeout in seconds (default: 1800)")
    p.add_argument("--voice-url", default=DEFAULT_VOICE_URL)
    p.add_argument("--key-path", default=DEFAULT_KEY_PATH)
    p.add_argument("--admin-header", default=DEFAULT_ADMIN_HEADER)
    p.add_argument("--think-model", default="general")
    p.add_argument("--quick-model", default="small")
    p.add_argument("--decision-model", default="decide")
    args = p.parse_args()

    manifest_path = os.path.join(PINNED_ROOT, args.harness, "manifest.json")
    if not os.path.exists(manifest_path):
        print("ERROR: pinned harness not found:", manifest_path, file=sys.stderr)
        sys.exit(1)
    with open(manifest_path, "r") as f:
        pinned = json.load(f)

    api_key = read_secret_line(args.key_path)
    if not api_key:
        print("ERROR: missing voice API key at:", args.key_path, file=sys.stderr)
        sys.exit(1)

    hat_path = os.path.join(PINNED_ROOT, args.harness, "hale-hat.md")
    hat_text = ""
    if os.path.exists(hat_path):
        with open(hat_path, "r") as f:
            hat_text = f.read()

    ts_slug = datetime.datetime.utcnow().strftime("%Y%m%d-%H%M%SZ")
    run_id = "{}__{}".format(args.label, ts_slug)
    out_json = os.path.join(RESULTS_ROOT, run_id + ".json")
    out_md = os.path.join(RESULTS_ROOT, run_id + ".md")

    model_meta = collect_voice_model_metadata(args.voice_url, args.model, args.admin_header, args.key_path)
    hale_wrapper = pinned["toolchain"]["wrapper"]

    doc = {
        "run_id": run_id,
        "label": args.label,
        "started_at_utc": utc_now(),
        "finished_at_utc": "",
        "suite_version": tasks.SUITE_VERSION,
        "suite_fingerprint": tasks.suite_fingerprint(),
        "pairing": {
            "harness": {
                "tag": pinned["tag"],
                "name": pinned["harness"]["name"],
                "git_short": pinned["harness"]["git_short"],
                "wand_agent_sha256": pinned["harness"]["binaries"]["wand-agent"]["sha256"],
                "hale_version": pinned["toolchain"]["version"],
                "hale_sha256": pinned["toolchain"]["sha256"],
                "hat_name": pinned["harness"]["hat"].get("name", "hale"),
                "hat_sha256": pinned["harness"]["hat"].get("sha256", ""),
                "depot_commit": pinned["depot"]["git_short"],
                "depot_snapshot_sha256": pinned["depot"].get("snapshot_sha256", ""),
                "workflow": "bare",
                "mode": "chat",
                "pure_single_model": True,
                "max_rounds": args.max_rounds,
            },
            "model": model_meta,
        },
        "results": {},
    }
    save_scorecard(out_json, doc)
    print("=== Pairing Benchmark: {} ===".format(run_id), flush=True)
    print("  Harness: {} (wand-agent {}, {}, depot {})".format(
        pinned["tag"], pinned["harness"]["binaries"]["wand-agent"]["sha256"][:12],
        pinned["toolchain"]["version"], pinned["depot"]["git_short"]
    ), flush=True)
    print("  Model:   {} -> {} ({} / {} on {} · nodes {})".format(
        model_meta["alias"], model_meta["catalog_model"], model_meta.get("recipe"),
        model_meta.get("variant"), model_meta.get("runtime"), ",".join(model_meta.get("nodes") or [])
    ), flush=True)

    wanted = [x.strip().upper() for x in args.tasks.split(",") if x.strip()]

    # P0
    if "P0" in wanted:
        doc["results"]["P0"] = run_p0_physics(args.voice_url, api_key, args.model, hale_wrapper, hat_text)
        save_scorecard(out_json, doc)

    # Sequential T1, T2, T3
    for tid in ("T1", "T2", "T3"):
        if tid not in wanted:
            continue
        spec = tasks.AGENTIC_TASKS[tid]
        work_dir = os.path.join(WORK_ROOT, run_id, tid)
        print("\n[{}] Preparing clean workspace: {}".format(tid, work_dir), flush=True)
        prepare_clean_workspace(work_dir, spec, pinned)
        print("[{}] Launching pinned wand-agent ({})...".format(tid, spec["title"]), flush=True)
        proc, meta = spawn_wand_agent(work_dir, spec, pinned, args, run_id)
        fin = wait_for_agents([(tid, proc, meta)], args.timeout)[tid]
        telem = parse_wand_telemetry(work_dir, spec, fin)
        print("[{}] Running objective oracles...".format(tid), flush=True)
        oracle = run_oracle(work_dir, spec, hale_wrapper)
        print(
            "[{}] RESULT: {} | smoke={}/{} | verify={} | seam={} | wall={:.1f}s | rounds={} | comp_err={} | edit_miss={} | tok/s={:.1f}".format(
                tid,
                "PASS" if oracle["all_passed"] else "FAIL",
                oracle["smoke_pass"], oracle["smoke_total"],
                "OK" if oracle["verify_passed"] else "FAIL",
                "OK" if oracle["seam_integrity"] else "FAIL",
                telem["wall_seconds"], telem["rounds"], telem["compile_errors"],
                telem["edit_misses"], telem["effective_tok_s"],
            ),
            flush=True,
        )
        doc["results"][tid] = {"task": spec["id"], "telemetry": telem, "oracle": oracle, "work_dir": os.path.relpath(work_dir, DEPOT_ROOT)}
        save_scorecard(out_json, doc)

    # Parallel T4 (T1 || T2)
    if "T4" in wanted:
        print("\n[T4] Preparing parallel workspaces (T1-catalog || T2-backends)...", flush=True)
        sub_specs = [("T1", tasks.AGENTIC_TASKS["T1"]), ("T2", tasks.AGENTIC_TASKS["T2"])]
        sub_dirs = {}
        entries = []
        t4_t0 = time.monotonic()
        for sub_id, spec in sub_specs:
            wd = os.path.join(WORK_ROOT, run_id, "T4_" + sub_id)
            prepare_clean_workspace(wd, spec, pinned)
            sub_dirs[sub_id] = wd
        print("[T4] Launching BOTH pinned wand-agents concurrently...", flush=True)
        for sub_id, spec in sub_specs:
            proc, meta = spawn_wand_agent(sub_dirs[sub_id], spec, pinned, args, run_id)
            entries.append(("T4-" + sub_id, proc, meta))
        fin_map = wait_for_agents(entries, args.timeout)
        combined_wall = round(time.monotonic() - t4_t0, 2)

        streams = {}
        tot_out = 0
        for sub_id, spec in sub_specs:
            telem = parse_wand_telemetry(sub_dirs[sub_id], spec, fin_map["T4-" + sub_id])
            print("[T4-{}] Running objective oracles sequentially...".format(sub_id), flush=True)
            oracle = run_oracle(sub_dirs[sub_id], spec, hale_wrapper)
            tot_out += telem["tokens_out"]
            streams[sub_id] = {"telemetry": telem, "oracle": oracle, "work_dir": sub_dirs[sub_id]}
            print(
                "[T4-{}] RESULT: {} | smoke={}/{} | wall={:.1f}s | rounds={} | tok/s={:.1f}".format(
                    sub_id, "PASS" if oracle["all_passed"] else "FAIL",
                    oracle["smoke_pass"], oracle["smoke_total"],
                    telem["wall_seconds"], telem["rounds"], telem["effective_tok_s"],
                ),
                flush=True,
            )

        doc["results"]["T4"] = {
            "both_passed": streams["T1"]["oracle"]["all_passed"] and streams["T2"]["oracle"]["all_passed"],
            "combined_wall_seconds": combined_wall,
            "total_tokens_out": tot_out,
            "aggregate_tok_s": round(tot_out / max(1.0, combined_wall), 2) if tot_out else 0.0,
            "streams": streams,
        }
        save_scorecard(out_json, doc)

    doc["finished_at_utc"] = utc_now()
    save_scorecard(out_json, doc)
    md = render_single_summary(doc)
    with open(out_md, "w") as f:
        f.write(md)

    print("\n" + md, flush=True)
    print("Scorecard JSON:", out_json, flush=True)
    print("Scorecard MD:  ", out_md, flush=True)


if __name__ == "__main__":
    main()
