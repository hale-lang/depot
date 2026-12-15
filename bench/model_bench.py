#!/usr/bin/env python3
"""Track 1: 100% Pure Single-Model Benchmark (depot-model-bench-v1).

Zero harness noise, zero side-models (guard/planner/decision). Every request hits
the target model directly on `voice` and asserts `voice.served` purity.

Measures:
  A. Cold-prefill speed & context scaling curve (short / medium / long x N repeats -> p50 & mean)
  B. 5-item structured tool-call & escaping battery (pass@1)
  C. 7-item cold-start Hale 0.44.0 coding & bug-fix suite (pass@1 & 1-turn compiler-repair pass@2,
     graded strictly by `hale verify` 0 findings + `hale run`)
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time

BENCH_ROOT = os.path.dirname(os.path.abspath(__file__))
DEPOT_ROOT = os.path.dirname(BENCH_ROOT)
PINNED_ROOT = os.path.join(BENCH_ROOT, "pinned")
RESULTS_ROOT = os.path.join(BENCH_ROOT, "results")

sys.path.insert(0, BENCH_ROOT)
import run_eval  # noqa: E402
import tasks  # noqa: E402

MODEL_SUITE_VERSION = "depot-model-bench-v1"

BUGGY_HALE_PROGRAM = r'''
type Item {
    id: String = "";
    qty: Int = 0;
}

@form(hashmap)
locus StockMap {
    capacity {
        pool entries of Item indexed_by id;
    }
}

locus Inventory {
    params {
        stock: StockMap = StockMap { };
        total: Int = 0;
    }

    fn add(id: String, qty: Int) -> Int fallible(String) {
        if qty <= 0 {
            fail "qty must be positive";
        }
        let cur = self.stock.get(id) or Item { id: id, qty: 0 }
        let updated = Item { id: id, qty: cur.qty + qty };
        self.stock.put(updated) or fail "map full";
        self.total = self.total + qty;
        return updated.qty;
    }

    fn get_qty(id: String) -> Int {
        let cur = self.stock.get(id) or {
            return -1;
        }
        return cur.qty;
    }
}

group inv_g = { Inventory };

main locus App {
    claims {
        inv_sealed: require sealed(all inv_g);
    }
    params {
        inv: Inventory = Inventory { };
    }
    fn check() -> Bool {
        let a = self.inv.add("bolt", 4) or return false;
        let b = self.inv.add("bolt", 6) or return false;
        let c = self.inv.get_qty("bolt");
        let missing = self.inv.get_qty("none");
        return a == 4 && b == 10 && c == 10 && missing == 0 && self.inv.total == 10;
    }
}

fn main() {
    let app = App { };
    if app.check() {
        println("PASS");
    } else {
        println("FAIL");
    }
}
'''.strip()

HALE_TASKS = [
    {
        "id": "hl_ring_sealed",
        "title": "@form(ring_buffer) + @sealed + fallible",
        "expect_stdout": "PASS 25",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
            "1. `type Entry { id: String = \"\"; weight: Int = 0; }`\n"
            "2. `@form(ring_buffer, cap = 4) locus EntryRing { capacity { pool items of Entry; } }`\n"
            "3. `@sealed locus Recorder` holding `ring: EntryRing = EntryRing { };` and `total: Int = 0;` "
            "with `fn record(id: String, weight: Int) -> Int fallible(String)` that fails if `weight < 0`, "
            "else pushes `Entry { id: id, weight: weight }` into `self.ring`, adds `weight` to `self.total`, "
            "and returns `self.total`.\n"
            "4. `fn main()` that constructs `Recorder`, records two valid entries (weights 10 and 15), verifies "
            "a negative weight fails, and prints `PASS 25` if everything holds (else prints `FAIL`).\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_hashmap_closure",
        "title": "@form(hashmap) + closure conservation invariant",
        "expect_stdout": "PASS",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
            "1. `type Slot { name: String = \"\"; bytes: Int = 0; }`\n"
            "2. `@form(hashmap) locus SlotMap { capacity { pool entries of Slot indexed_by name; } }`\n"
            "3. `@sealed locus QuotaLedger` holding `slots: SlotMap = SlotMap { };`, `added: Int = 0;`, "
            "`removed: Int = 0;`, `used: Int = 0;`, with a `closure` invariant asserting `self.used == self.added - self.removed` "
            "and `self.used >= 0`.\n"
            "4. Methods `fn upsert(name: String, bytes: Int) fallible(String)` (handles overwrite delta correctly so "
            "`used`, `added`, `removed` stay conserved) and `fn remove(name: String) fallible(String)`.\n"
            "5. `fn main()` that upserts `a=100`, overwrites `a=60`, upserts `b=40`, removes `a`, asserts `used == 40`, "
            "and prints `PASS`.\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_bus_routing",
        "title": "keyed_by topic + where key == bus routing",
        "expect_stdout": "PASS",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence demonstrating typed bus routing:\n"
            "1. `type Ping { room: String = \"\"; value: Int = 0; }`\n"
            "2. `topic Posted { payload: Ping; keyed_by room; }`\n"
            "3. `@sealed locus Room` with `params { name: String = \"\"; sum: Int = 0; count: Int = 0; }`, "
            "`bus { subscribe Posted as on_ping where key == self.name; }`, and `fn on_ping(p: Ping)` adding `p.value` to `self.sum` "
            "and incrementing `self.count`.\n"
            "4. `main locus Hub` holding two rooms (`alpha` and `beta`), `bus { publish Posted; }`, and a method `fn run_check() -> Bool` "
            "that publishes `Ping { room: \"alpha\", value: 7 }`, `Ping { room: \"beta\", value: 3 }`, `Ping { room: \"alpha\", value: 5 }`, "
            "and returns `true` iff `alpha.sum == 12 && alpha.count == 2 && beta.sum == 3 && beta.count == 1`.\n"
            "5. `fn main()` constructs `Hub` and prints `PASS` if `run_check()` returns true.\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_wire_patch",
        "title": "@wire_case enum + x?: T PATCH api_decode",
        "expect_stdout": "PASS",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
            "1. `@wire_case(snake) type Tier = enum { Hot, Warm, Cold };`\n"
            "2. `type PatchBucket { name: String = \"\" json:\"name\"; tier?: Tier json:\"tier\"; max_bytes?: Int json:\"max_bytes\"; }`\n"
            "3. `fn main()` that decodes `r#\"{\"name\":\"logs\",\"tier\":\"cold\"}\"#` via `PatchBucket::api_decode(...)`, "
            "asserts `p.name == \"logs\" && p.has_tier && p.tier == Tier::Cold && !p.has_max_bytes && Tier::name(p.tier) == \"cold\"`, "
            "and prints `PASS` (else `FAIL`).\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_secret_sigv4",
        "title": "0.44.0 std::secret::Credential + std::hex::encode reveal gate",
        "expect_stdout": "PASS",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
            "1. Pure helper `fn hmac_hex(key: String, msg: String) -> String` returning "
            "`std::hex::encode(std::crypto::hmac_sha256(std::bytes::from_string(key), std::bytes::from_string(msg)))`.\n"
            "2. `@sealed locus SignedClient` holding `secret: std::secret::Credential = std::secret::Credential { vault: \"bench-s3\" };` "
            "and a method `fn signed_get(url: std::http::Url, msg: String) -> Int fallible(String)` that calls `std::http::request(...)` "
            "passing `\"X-Sig: \" + std::hex::encode(std::crypto::hmac_sha256(std::bytes::from_string(self.secret.reveal_text()), std::bytes::from_string(msg)))` "
            "in headers (single-statement reveal rule — Hale 0.44.0 permits `std::hex::encode` directly inside reveal).\n"
            "3. `fn main()` does NOT dial the network; it tests `hmac_hex(\"key\", \"msg\")` has length 64 and equals a second call "
            "(deterministic), then prints `PASS`.\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_claims_law",
        "title": "main locus + claims (sealed + forbid reaches avoiding)",
        "expect_stdout": "PASS",
        "prompt": (
            "Write a single complete Hale 0.44.0 source file inside one ```hale code fence with:\n"
            "1. `@sealed locus VaultCore { params { count: Int = 0; } fn inc() -> Int { self.count = self.count + 1; return self.count; } }`\n"
            "2. `@sealed locus GateRouter { params { core: VaultCore = VaultCore { }; } fn bump() -> Int { return self.core.inc(); } }`\n"
            "3. `locus Edge { params { router: GateRouter = GateRouter { }; } fn handle() -> Int { return self.router.bump(); } }`\n"
            "4. Groups `edge_g = { Edge }`, `router_g = { GateRouter }`, `core_g = { VaultCore }`, `net_g = { std::http::* }`.\n"
            "5. `main locus Service` with `claims` proving:\n"
            "   - `core_sealed: require sealed(all core_g);`\n"
            "   - `edge_via_router: forbid reaches(edge_g, core_g) avoiding router_g;`\n"
            "   - `core_no_net: forbid reaches(core_g, net_g);`\n"
            "6. `fn main()` constructs `Service`, calls `edge.handle()` twice, verifies result is `2`, and prints `PASS`.\n"
            "Must pass `hale verify` with 0 findings and `hale run`."
        ),
    },
    {
        "id": "hl_bugfix_patch",
        "title": "Surgical 3-bug fix in broken Hale program",
        "expect_stdout": "PASS",
        "prompt": (
            "The Hale 0.44.0 program below has several compile, verification, and logic bugs (including missing `@sealed`, "
            "missing semicolons / invalid `or return` syntax, and wrong missing-key return value). "
            "Fix ALL bugs while preserving the locus/claim structure, and output the complete corrected file inside one ```hale code fence. "
            "Must pass `hale verify` with 0 findings and print `PASS` under `hale run`.\n\n"
            "```hale\n" + BUGGY_HALE_PROGRAM + "\n```"
        ),
    },
]


def model_suite_fingerprint():
    payload = json.dumps(
        {"version": MODEL_SUITE_VERSION, "hale_tasks": HALE_TASKS, "physics_tools": tasks.PHYSICS_TOOLS},
        sort_keys=True,
    ).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def extract_hale_code(text):
    m = re.search(r"```(?:hale)?\s*\n(.*?)```", text or "", re.S)
    return m.group(1) if m else ""


def grade_hale_code(code, expect_stdout, hale_wrapper):
    if not code.strip():
        return False, "verify", "no ```hale code block in response"
    with tempfile.TemporaryDirectory(prefix="depot-mbench-") as td:
        hl_path = os.path.join(td, "task.hl")
        with open(hl_path, "w") as f:
            f.write(code)
        v_res = subprocess.run([hale_wrapper, "verify", hl_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        v_out = (v_res.stdout + v_res.stderr).decode("utf-8", errors="replace").strip()
        if v_res.returncode != 0 or "0 findings" not in v_out:
            return False, "verify", v_out[:1200]
        r_res = subprocess.run([hale_wrapper, "run", hl_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        r_out = (r_res.stdout + r_res.stderr).decode("utf-8", errors="replace").strip()
        if r_res.returncode != 0 or expect_stdout not in r_out:
            return False, "run", "rc={} out={!r} (expected {!r})".format(r_res.returncode, r_out[:400], expect_stdout)
        return True, "ok", r_out[:200]


def record_served(tracker, served):
    if not served:
        return
    key = "{}|{}|{}".format(served.get("model", ""), served.get("quantization", ""), served.get("seat", ""))
    tracker[key] = tracker.get(key, 0) + 1


def summarize_samples(samples):
    if not samples:
        return {}
    ttfts = [s["ttft_ms"] for s in samples]
    prefills = [s["prefill_tok_s"] for s in samples]
    decodes = [s["decode_tok_s"] for s in samples]
    return {
        "n": len(samples),
        "prompt_tokens": samples[0]["prompt_tokens"],
        "completion_tokens_mean": round(statistics.mean([s["completion_tokens"] for s in samples]), 1),
        "ttft_ms_p50": round(statistics.median(ttfts), 1),
        "ttft_ms_mean": round(statistics.mean(ttfts), 1),
        "prefill_tok_s_p50": round(statistics.median(prefills), 1),
        "prefill_tok_s_mean": round(statistics.mean(prefills), 1),
        "decode_tok_s_p50": round(statistics.median(decodes), 2),
        "decode_tok_s_mean": round(statistics.mean(decodes), 2),
        "samples": samples,
    }


def render_md(doc):
    m = doc["pairing"]["model"]
    h = doc["pairing"]["harness"]
    p = doc["purity"]
    lines = [
        "# Pure Single-Model Benchmark: `{}`".format(doc["label"]),
        "",
        "- **Run ID:** `{}` ({})".format(doc["run_id"], doc["started_at_utc"]),
        "- **Suite:** `{}` (`{}`)".format(doc["suite_version"], doc["suite_fingerprint"][:12]),
        "- **Model:** `{}` -> `{}` (`{}` / `{}` on `{}` · nodes `{}`)".format(
            m["alias"], m["catalog_model"], m.get("recipe", "?"), m.get("variant", "?"),
            m.get("runtime", "?"), ",".join(m.get("nodes") or []),
        ),
        "- **Toolchain / Hat:** `{}` (`{}`), hat `{}` (`{}`)".format(
            h["hale_version"], h["hale_sha256"][:12], h["hat_name"], h["hat_sha256"][:12]
        ),
        "- **Single-Model Purity:** **{}** (`served_seats={}`)".format(
            "VERIFIED 100%" if p["single_model_verified"] else "FAILED", p["served_counts"]
        ),
        "",
        "## A. Speed & Context Scaling (Cold Prefill, {} repeats/tier)".format(doc["repeats"]),
        "| Context Tier | Prompt tok | TTFT p50 (ms) | Prefill p50 (tok/s) | Decode p50 (tok/s) | Decode mean (tok/s) |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for tier in ("short", "medium", "long"):
        s = doc["speed"].get(tier, {})
        if s:
            lines.append("| `{}` | {:,} | {:.1f} | {:.1f} | {:.2f} | {:.2f} |".format(
                tier, s["prompt_tokens"], s["ttft_ms_p50"], s["prefill_tok_s_p50"],
                s["decode_tok_s_p50"], s["decode_tok_s_mean"]
            ))

    tb = doc["tool_battery"]
    lines.extend([
        "",
        "## B. Structured Tool-Call Precision: **{}/{}**".format(tb["passed"], tb["total"]),
        "| Check | Pass | Detail |",
        "|---|---|---|",
    ])
    for c in tb["checks"]:
        lines.append("| `{}` | {} | `{}` |".format(c["name"], "PASS" if c["passed"] else "FAIL", str(c["detail"])[:80]))

    hb = doc["hale_suite"]
    lines.extend([
        "",
        "## C. Cold-Start Hale 0.44.0 Coding Suite: **pass@1 = {}/{}** · **pass@2 = {}/{}**".format(
            hb["pass_at_1"], hb["total"], hb["pass_at_2"], hb["total"]
        ),
        "| Task | pass@1 | pass@2 | Attempt 1 Out Tok | Attempt 1 Decode tok/s | Notes |",
        "|---|---|---|---:|---:|---|",
    ])
    for r in hb["tasks"]:
        lines.append("| `{}` | {} | {} | {:,} | {:.1f} | {} |".format(
            r["id"],
            "PASS" if r["pass_at_1"] else "FAIL",
            "PASS" if r["pass_at_2"] else "FAIL",
            r["attempt1"]["completion_tokens"],
            r["attempt1"]["decode_tok_s"],
            r["note"][:90].replace("\n", " "),
        ))
    lines.append("")
    return "\n".join(lines)


def main():
    p = argparse.ArgumentParser(description="Run Track 1 pure single-model benchmark (zero side-models).")
    p.add_argument("--harness", required=True, help="Pinned harness tag (for hale version + hat)")
    p.add_argument("--model", default="coding", help="Voice model alias (default: coding)")
    p.add_argument("--label", required=True, help="Label for this model run")
    p.add_argument("--repeats", type=int, default=3, help="Repeats per context speed tier (default: 3)")
    p.add_argument("--temperature", type=float, default=0.6, help="Sampling temperature (default: 0.6; 0.0 loops DeepSeek thinking)")
    p.add_argument("--top-p", type=float, default=0.95, help="Sampling top_p (default: 0.95)")
    p.add_argument("--voice-url", default=run_eval.DEFAULT_VOICE_URL)
    p.add_argument("--key-path", default=run_eval.DEFAULT_KEY_PATH)
    p.add_argument("--admin-header", default=run_eval.DEFAULT_ADMIN_HEADER)
    args = p.parse_args()

    manifest_path = os.path.join(PINNED_ROOT, args.harness, "manifest.json")
    with open(manifest_path, "r") as f:
        pinned = json.load(f)
    hat_path = os.path.join(PINNED_ROOT, args.harness, "hale-hat.md")
    with open(hat_path, "r") as f:
        hat_text = f.read()

    api_key = run_eval.read_secret_line(args.key_path)
    hale_wrapper = pinned["toolchain"]["wrapper"]
    model_meta = run_eval.collect_voice_model_metadata(args.voice_url, args.model, args.admin_header, args.key_path)

    ts_slug = datetime.datetime.utcnow().strftime("%Y%m%d-%H%M%SZ")
    run_id = "model__{}__{}".format(args.label, ts_slug)
    out_json = os.path.join(RESULTS_ROOT, run_id + ".json")
    out_md = os.path.join(RESULTS_ROOT, run_id + ".md")
    os.makedirs(RESULTS_ROOT, exist_ok=True)

    served_counts = {}
    print("=== Track 1 Pure Single-Model Benchmark: {} ===".format(run_id), flush=True)
    print("  Model: {} -> {} ({} / {} on {} · nodes {})".format(
        model_meta["alias"], model_meta["catalog_model"], model_meta.get("recipe"),
        model_meta.get("variant"), model_meta.get("runtime"), ",".join(model_meta.get("nodes") or [])
    ), flush=True)

    # A. Cold-prefill speed curve
    spec_md = run_eval.read_depot_text("SPEC.md")
    seams_md = run_eval.read_depot_text("SEAMS.md")
    proto_hl = run_eval.read_depot_text("proto/proto.hl")
    catalog_hl = run_eval.read_depot_text("catalog/catalog.hl")
    backends_hl = run_eval.read_depot_text("backends/backends.hl")

    tier_bodies = {
        "short": (
            "You are a concise systems engineer.",
            "In 6 crisp bullet points, explain why content-addressed blob storage simplifies atomic staging, deduplication, and SHA-256 verification.",
            384,
        ),
        "medium": (
            "You are a Hale architect reviewing repository contracts. Be concise.",
            "List every locked method on `BucketCatalog` and every variant of `DepotError`.\n\n"
            "=== SPEC.md ===\n" + spec_md + "\n\n=== SEAMS.md ===\n" + seams_md + "\n\n=== proto/proto.hl ===\n" + proto_hl,
            512,
        ),
        "long": (
            "You are a Hale architect auditing error handling across seeds. Be concise.",
            "Audit every `BackendDown`, `QuotaExceeded`, and `Conflict` path across these files, naming exact functions.\n\n"
            "=== SPEC.md ===\n" + spec_md + "\n\n=== SEAMS.md ===\n" + seams_md
            + "\n\n=== proto/proto.hl ===\n" + proto_hl
            + "\n\n=== catalog/catalog.hl ===\n" + catalog_hl
            + "\n\n=== backends/backends.hl ===\n" + backends_hl,
            512,
        ),
    }

    speed_out = {}
    for tier in ("short", "medium", "long"):
        sys_p, base_u, max_tok = tier_bodies[tier]
        samples = []
        for rep in range(1, args.repeats + 1):
            # Unique leading nonce forces true cold prefill on each repeat
            nonce = "[Benchmark probe {}-rep-{}-{}] ".format(tier, rep, ts_slug)
            r = run_eval.stream_chat_completion(
                args.voice_url,
                api_key,
                {
                    "model": args.model,
                    "stream": True,
                    "stream_options": {"include_usage": True},
                    "temperature": args.temperature,
                    "top_p": args.top_p,
                    "max_tokens": max_tok,
                    "messages": [
                        {"role": "system", "content": nonce + sys_p},
                        {"role": "user", "content": base_u},
                    ],
                },
                timeout=180,
            )
            record_served(served_counts, r["served"])
            s_rec = {
                "rep": rep,
                "prompt_tokens": r["prompt_tokens"],
                "completion_tokens": r["completion_tokens"],
                "ttft_ms": r["ttft_ms"],
                "total_ms": r["total_ms"],
                "prefill_tok_s": r["prefill_tok_s"],
                "decode_tok_s": r["decode_tok_s"],
                "finish_reason": r["finish_reason"],
            }
            samples.append(s_rec)
            print("  [speed/{} #{}/{}] in={} out={} TTFT={}ms prefill={} tok/s decode={} tok/s".format(
                tier, rep, args.repeats, r["prompt_tokens"], r["completion_tokens"],
                r["ttft_ms"], r["prefill_tok_s"], r["decode_tok_s"]
            ), flush=True)
        speed_out[tier] = summarize_samples(samples)

    # B. 5-item tool-call precision battery
    tool_checks = []

    def call_tools(msg):
        r = run_eval.stream_chat_completion(
            args.voice_url,
            api_key,
            {
                "model": args.model,
                "stream": True,
                "stream_options": {"include_usage": True},
                "temperature": args.temperature,
                "top_p": args.top_p,
                "max_tokens": 1024,
                "tools": tasks.PHYSICS_TOOLS,
                "messages": [
                    {"role": "system", "content": "You are a precise coding agent. Use tools when asked; obey exact paths and strings."},
                    {"role": "user", "content": msg},
                ],
            },
            timeout=120,
        )
        record_served(served_counts, r["served"])
        return r

    def tc_args(tc):
        try:
            return json.loads((tc.get("function") or {}).get("arguments", "")), None
        except Exception as e:
            return None, str(e)

    r = call_tools("Read the file `proto/proto.hl` using Files__read.")
    ok = len(r["tool_calls"]) == 1 and r["tool_calls"][0]["function"]["name"] == "Files__read" and (tc_args(r["tool_calls"][0])[0] or {}).get("path") == "proto/proto.hl"
    tool_checks.append({"name": "tc_single_read", "passed": ok, "detail": "calls={}".format(len(r["tool_calls"]))})

    r = call_tools("In a single turn with parallel tool calls, call `Files__read` on all three files: `SPEC.md`, `SEAMS.md`, and `proto/proto.hl`.")
    paths = set()
    for tc in r["tool_calls"]:
        if tc["function"]["name"] == "Files__read":
            a, e = tc_args(tc)
            if not e and isinstance(a, dict) and a.get("path"):
                paths.add(a["path"])
    tool_checks.append({"name": "tc_parallel_3", "passed": {"SPEC.md", "SEAMS.md", "proto/proto.hl"}.issubset(paths), "detail": "paths={}".format(sorted(paths))})

    wt = 'body: r#"{"ok":true,"service":"depot"}"#,'
    wr = 'body: r#"{"ok":true,"service":"depot","v":2}"#,'
    r = call_tools("Call `Files__edit` on `gateway/main.hl` with exact target:\n" + wt + "\nand exact replacement:\n" + wr)
    ok = False
    if r["tool_calls"] and r["tool_calls"][0]["function"]["name"] == "Files__edit":
        a, e = tc_args(r["tool_calls"][0])
        ok = (not e and isinstance(a, dict) and a.get("path") == "gateway/main.hl" and (a.get("target") or "").strip() == wt and (a.get("replacement") or "").strip() == wr)
    tool_checks.append({"name": "tc_exact_escape", "passed": ok, "detail": "calls={}".format(len(r["tool_calls"]))})

    r = call_tools("Use `Admin__policy_set` to set tool `Ops::exec` to policy `ask`.")
    ok = False
    if len(r["tool_calls"]) == 1 and r["tool_calls"][0]["function"]["name"] == "Admin__policy_set":
        a, e = tc_args(r["tool_calls"][0])
        ok = (not e and isinstance(a, dict) and a.get("tool") == "Ops::exec" and a.get("policy") == "ask")
    tool_checks.append({"name": "tc_enum_policy", "passed": ok, "detail": "calls={}".format(len(r["tool_calls"]))})

    r = call_tools("Without calling any tools, reply with the exact product of 17 * 23.")
    ok = len(r["tool_calls"]) == 0 and "391" in (r["content"] or "")
    tool_checks.append({"name": "tc_no_tool", "passed": ok, "detail": "calls={} content={!r}".format(len(r["tool_calls"]), (r["content"] or "")[:40])})

    tb_passed = sum(1 for c in tool_checks if c["passed"])
    print("  [tool_battery] {}/{} passed".format(tb_passed, len(tool_checks)), flush=True)
    for c in tool_checks:
        print("    {} {}: {}".format("OK  " if c["passed"] else "FAIL", c["name"], c["detail"]), flush=True)

    # C. 7-item cold-start Hale 0.44.0 coding suite (pass@1 + pass@2 compiler repair)
    hale_results = []
    for ht in HALE_TASKS:
        print("  [hale/{}] Attempt 1 ({})...".format(ht["id"], ht["title"]), flush=True)
        msgs = [
            {"role": "system", "content": hat_text},
            {"role": "user", "content": ht["prompt"]},
        ]
        r1 = run_eval.stream_chat_completion(
            args.voice_url,
            api_key,
            {
                "model": args.model,
                "stream": True,
                "stream_options": {"include_usage": True},
                "temperature": args.temperature,
                "top_p": args.top_p,
                "max_tokens": 6144,
                "messages": msgs,
            },
            timeout=240,
        )
        record_served(served_counts, r1["served"])
        code1 = extract_hale_code(r1["content"])
        ok1, stage1, det1 = grade_hale_code(code1, ht["expect_stdout"], hale_wrapper)
        rec = {
            "id": ht["id"],
            "title": ht["title"],
            "pass_at_1": ok1,
            "pass_at_2": ok1,
            "attempt1": {
                "ok": ok1,
                "stage": stage1,
                "detail": det1,
                "prompt_tokens": r1["prompt_tokens"],
                "completion_tokens": r1["completion_tokens"],
                "ttft_ms": r1["ttft_ms"],
                "decode_tok_s": r1["decode_tok_s"],
                "finish_reason": r1["finish_reason"],
            },
            "attempt2": None,
            "note": "pass@1" if ok1 else "a1 {}: {}".format(stage1, det1[:140]),
        }
        print("    attempt1: {} ({}) out={} tok/s={} finish={}".format(
            "PASS" if ok1 else "FAIL", stage1, r1["completion_tokens"], r1["decode_tok_s"], r1["finish_reason"]
        ), flush=True)

        if not ok1:
            print("  [hale/{}] Attempt 2 (compiler-feedback repair)...".format(ht["id"]), flush=True)
            msgs2 = msgs + [
                {"role": "assistant", "content": r1["content"] or "(response truncated in reasoning before emitting code)"},
                {
                    "role": "user",
                    "content": (
                        "Your previous attempt failed at `{}` with:\n```\n{}\n```\n"
                        "Keep reasoning concise and output the complete fixed Hale 0.44.0 file inside one ```hale code fence."
                    ).format(stage1, det1),
                },
            ]
            r2 = run_eval.stream_chat_completion(
                args.voice_url,
                api_key,
                {
                    "model": args.model,
                    "stream": True,
                    "stream_options": {"include_usage": True},
                    "temperature": args.temperature,
                    "top_p": args.top_p,
                    "max_tokens": 6144,
                    "messages": msgs2,
                },
                timeout=240,
            )
            record_served(served_counts, r2["served"])
            code2 = extract_hale_code(r2["content"])
            ok2, stage2, det2 = grade_hale_code(code2, ht["expect_stdout"], hale_wrapper)
            rec["pass_at_2"] = ok2
            rec["attempt2"] = {
                "ok": ok2,
                "stage": stage2,
                "detail": det2,
                "prompt_tokens": r2["prompt_tokens"],
                "completion_tokens": r2["completion_tokens"],
                "ttft_ms": r2["ttft_ms"],
                "decode_tok_s": r2["decode_tok_s"],
                "finish_reason": r2["finish_reason"],
            }
            rec["note"] = "pass@2 (repaired from {})".format(stage1) if ok2 else "FAIL a2 {}: {}".format(stage2, det2[:140])
            print("    attempt2: {} ({}) out={} tok/s={} finish={}".format(
                "PASS" if ok2 else "FAIL", stage2, r2["completion_tokens"], r2["decode_tok_s"], r2["finish_reason"]
            ), flush=True)

        hale_results.append(rec)

    p1 = sum(1 for x in hale_results if x["pass_at_1"])
    p2 = sum(1 for x in hale_results if x["pass_at_2"])
    # Purity check: exactly 1 unique served model/quantization across all calls
    unique_models = set(k.rsplit("|", 1)[0] for k in served_counts.keys())
    purity = {
        "single_model_verified": len(unique_models) == 1 and sum(served_counts.values()) > 0,
        "unique_models": sorted(unique_models),
        "served_counts": served_counts,
    }

    doc = {
        "run_id": run_id,
        "label": args.label,
        "track": "track1-pure-model",
        "started_at_utc": ts_slug,
        "finished_at_utc": run_eval.utc_now(),
        "suite_version": MODEL_SUITE_VERSION,
        "suite_fingerprint": model_suite_fingerprint(),
        "repeats": args.repeats,
        "pairing": {
            "harness": {
                "tag": pinned["tag"],
                "name": "direct-api",
                "hale_version": pinned["toolchain"]["version"],
                "hale_sha256": pinned["toolchain"]["sha256"],
                "hat_name": pinned["harness"]["hat"].get("name", "hale"),
                "hat_sha256": pinned["harness"]["hat"].get("sha256", ""),
                "depot_commit": pinned["depot"]["git_short"],
                "temperature": args.temperature,
                "top_p": args.top_p,
            },
            "model": model_meta,
        },
        "purity": purity,
        "speed": speed_out,
        "tool_battery": {"passed": tb_passed, "total": len(tool_checks), "checks": tool_checks},
        "hale_suite": {"pass_at_1": p1, "pass_at_2": p2, "total": len(hale_results), "tasks": hale_results},
    }

    run_eval.save_scorecard(out_json, doc)
    md = render_md(doc)
    with open(out_md, "w") as f:
        f.write(md)

    print("\n" + md, flush=True)
    print("Track 1 JSON:", out_json, flush=True)
    print("Track 1 MD:  ", out_md, flush=True)


if __name__ == "__main__":
    main()
