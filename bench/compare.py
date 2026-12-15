#!/usr/bin/env python3
"""Head-to-head (harness, model) pairing delta analyzer for depot-bench-v1."""
import argparse
import json
import os
import sys


def load_json(path):
    with open(path, "r") as f:
        return json.load(f)


def fmt_num(val, suffix="", decimals=1):
    if val is None:
        return "—"
    if isinstance(val, bool):
        return "yes" if val else "no"
    if isinstance(val, int) and decimals == 0:
        return "{:,}{}".format(val, suffix)
    return ("{:." + str(decimals) + "f}{}").format(float(val), suffix)


def fmt_delta(a, b, suffix="", decimals=1, lower_is_better=False, show_pct=True):
    if a is None or b is None:
        return "—"
    diff = float(b) - float(a)
    sign = "+" if diff > 0 else ""
    if decimals == 0:
        raw = "{}{:.0f}{}".format(sign, diff, suffix)
    else:
        raw = ("{}{:." + str(decimals) + "f}{}").format(sign, diff, suffix)
    pct = ""
    if show_pct and float(a) != 0.0:
        p = (diff / abs(float(a))) * 100.0
        pct = " ({}{:.1f}%)".format("+" if p > 0 else "", p)
    marker = ""
    if abs(diff) > 1e-9:
        better = (diff < 0) if lower_is_better else (diff > 0)
        marker = " [better]" if better else " [worse]"
    return raw + pct + marker


def pairing_axis_check(base, cand):
    bh = base.get("pairing", {}).get("harness", {})
    ch = cand.get("pairing", {}).get("harness", {})
    bm = base.get("pairing", {}).get("model", {})
    cm = cand.get("pairing", {}).get("model", {})

    harness_keys = [
        ("wand_agent_sha256", bh.get("wand_agent_sha256"), ch.get("wand_agent_sha256")),
        ("hale_version", bh.get("hale_version"), ch.get("hale_version")),
        ("hale_sha256", bh.get("hale_sha256"), ch.get("hale_sha256")),
        ("hat_sha256", bh.get("hat_sha256"), ch.get("hat_sha256")),
        ("depot_commit", bh.get("depot_commit"), ch.get("depot_commit")),
        ("suite_fingerprint", base.get("suite_fingerprint"), cand.get("suite_fingerprint")),
        ("workflow", bh.get("workflow"), ch.get("workflow")),
        ("max_rounds", bh.get("max_rounds"), ch.get("max_rounds")),
    ]
    model_keys = [
        ("alias", bm.get("alias"), cm.get("alias")),
        ("catalog_model", bm.get("catalog_model"), cm.get("catalog_model")),
        ("recipe", bm.get("recipe"), cm.get("recipe")),
        ("variant", bm.get("variant"), cm.get("variant")),
        ("runtime", bm.get("runtime"), cm.get("runtime")),
        ("nodes", bm.get("nodes"), cm.get("nodes")),
    ]

    h_diffs = [(k, a, b) for k, a, b in harness_keys if a != b]
    m_diffs = [(k, a, b) for k, a, b in model_keys if a != b]

    if not h_diffs and m_diffs:
        axis = "MODEL DELTA (harness strictly pinned)"
    elif h_diffs and not m_diffs:
        axis = "HARNESS DELTA (model strictly pinned)"
    elif not h_diffs and not m_diffs:
        axis = "REPEATABILITY CHECK (identical harness & model — variance only)"
    else:
        axis = "WARNING: BOTH HARNESS AND MODEL VARIED (confounded comparison)"
    return axis, h_diffs, m_diffs


def render_track1_report(base, cand):
    lines = []
    b_label = base.get("label", "baseline")
    c_label = cand.get("label", "candidate")
    axis, h_diffs, m_diffs = pairing_axis_check(base, cand)
    bm = base.get("pairing", {}).get("model", {})
    cm = cand.get("pairing", {}).get("model", {})

    lines.append("# Pure Single-Model Benchmark Delta: `{}` vs `{}`".format(b_label, c_label))
    lines.append("")
    lines.append("- **Experiment:** {}".format(axis))
    lines.append("- **Suite:** `{}` (`{}`)".format(base.get("suite_version", "?"), (base.get("suite_fingerprint") or "")[:12]))
    lines.append("- **Baseline:** `{}` — `{}/{}` ({}, `{}`) · purity={}".format(
        b_label, bm.get("recipe", "?"), bm.get("variant", "?"), bm.get("runtime", "?"),
        ",".join(bm.get("nodes") or []), base.get("purity", {}).get("single_model_verified"),
    ))
    lines.append("- **Candidate:** `{}` — `{}/{}` ({}, `{}`) · purity={}".format(
        c_label, cm.get("recipe", "?"), cm.get("variant", "?"), cm.get("runtime", "?"),
        ",".join(cm.get("nodes") or []), cand.get("purity", {}).get("single_model_verified"),
    ))
    if h_diffs:
        lines.append("- **Harness/toolchain diffs:** " + ", ".join("`{}`: `{}` -> `{}`".format(k, a, b) for k, a, b in h_diffs))
    if m_diffs:
        lines.append("- **Model diffs:** " + ", ".join("`{}`: `{}` -> `{}`".format(k, a, b) for k, a, b in m_diffs))
    lines.append("")

    lines.append("## A. Cold-Prefill Speed & Context Scaling (p50)")
    lines.append("| Metric | Baseline (`{}`) | Candidate (`{}`) | Delta |".format(b_label, c_label))
    lines.append("|---|---:|---:|---|")
    for tier in ("short", "medium", "long"):
        bs = base.get("speed", {}).get(tier, {})
        cs = cand.get("speed", {}).get(tier, {})
        if bs or cs:
            lines.append("| `{}` TTFT p50 (ms) | {} | {} | {} |".format(
                tier, fmt_num(bs.get("ttft_ms_p50"), " ms", 1), fmt_num(cs.get("ttft_ms_p50"), " ms", 1),
                fmt_delta(bs.get("ttft_ms_p50"), cs.get("ttft_ms_p50"), " ms", 1, lower_is_better=True),
            ))
            lines.append("| `{}` prefill p50 (tok/s) | {} | {} | {} |".format(
                tier, fmt_num(bs.get("prefill_tok_s_p50"), "", 1), fmt_num(cs.get("prefill_tok_s_p50"), "", 1),
                fmt_delta(bs.get("prefill_tok_s_p50"), cs.get("prefill_tok_s_p50"), " tok/s", 1, lower_is_better=False),
            ))
            lines.append("| `{}` decode p50 (tok/s) | {} | {} | {} |".format(
                tier, fmt_num(bs.get("decode_tok_s_p50"), "", 2), fmt_num(cs.get("decode_tok_s_p50"), "", 2),
                fmt_delta(bs.get("decode_tok_s_p50"), cs.get("decode_tok_s_p50"), " tok/s", 2, lower_is_better=False),
            ))

    btb = base.get("tool_battery", {})
    ctb = cand.get("tool_battery", {})
    bh = base.get("hale_suite", {})
    ch = cand.get("hale_suite", {})
    lines.extend([
        "",
        "## B & C. Tool Precision & Cold-Start Hale 0.44.0 Coding",
        "| Metric | Baseline (`{}`) | Candidate (`{}`) | Delta |".format(b_label, c_label),
        "|---|---:|---:|---|",
        "| Tool-call precision | {}/{} | {}/{} | {} |".format(
            btb.get("passed", "—"), btb.get("total", "—"), ctb.get("passed", "—"), ctb.get("total", "—"),
            fmt_delta(btb.get("passed"), ctb.get("passed"), "", 0, lower_is_better=False, show_pct=False),
        ),
        "| Hale 0.44.0 pass@1 | {}/{} | {}/{} | {} |".format(
            bh.get("pass_at_1", "—"), bh.get("total", "—"), ch.get("pass_at_1", "—"), ch.get("total", "—"),
            fmt_delta(bh.get("pass_at_1"), ch.get("pass_at_1"), "", 0, lower_is_better=False, show_pct=False),
        ),
        "| Hale 0.44.0 pass@2 (repair) | {}/{} | {}/{} | {} |".format(
            bh.get("pass_at_2", "—"), bh.get("total", "—"), ch.get("pass_at_2", "—"), ch.get("total", "—"),
            fmt_delta(bh.get("pass_at_2"), ch.get("pass_at_2"), "", 0, lower_is_better=False, show_pct=False),
        ),
        "",
        "### Per-Task Hale Breakdown",
        "| Task | Baseline (p@1 / p@2) | Candidate (p@1 / p@2) | Base Out Tok | Cand Out Tok |",
        "|---|---|---|---:|---:|",
    ])
    bmap = {x["id"]: x for x in bh.get("tasks", [])}
    cmap = {x["id"]: x for x in ch.get("tasks", [])}
    for tid in sorted(set(list(bmap.keys()) + list(cmap.keys()))):
        bx = bmap.get(tid, {})
        cx = cmap.get(tid, {})
        bs = "{}/{}".format("P" if bx.get("pass_at_1") else "F", "P" if bx.get("pass_at_2") else "F") if bx else "—"
        cs = "{}/{}".format("P" if cx.get("pass_at_1") else "F", "P" if cx.get("pass_at_2") else "F") if cx else "—"
        bo = (bx.get("attempt1") or {}).get("completion_tokens")
        co = (cx.get("attempt1") or {}).get("completion_tokens")
        lines.append("| `{}` | {} | {} | {} | {} |".format(tid, bs, cs, fmt_num(bo, "", 0), fmt_num(co, "", 0)))
    lines.append("")
    return "\n".join(lines)


def render_report(base, cand):
    if base.get("track") == "track1-pure-model" or cand.get("track") == "track1-pure-model":
        return render_track1_report(base, cand)
    lines = []
    b_label = base.get("label", "baseline")
    c_label = cand.get("label", "candidate")
    axis, h_diffs, m_diffs = pairing_axis_check(base, cand)

    bh = base.get("pairing", {}).get("harness", {})
    ch = cand.get("pairing", {}).get("harness", {})
    bm = base.get("pairing", {}).get("model", {})
    cm = cand.get("pairing", {}).get("model", {})

    lines.append("# Pairing Benchmark Delta: `{}` vs `{}`".format(b_label, c_label))
    lines.append("")
    lines.append("- **Experiment:** {}".format(axis))
    lines.append("- **Suite:** `{}` (`{}`)".format(
        base.get("suite_version", "?"), (base.get("suite_fingerprint") or "")[:12]
    ))
    lines.append("- **Baseline:** `{}` (`{}`) — harness `{}`, model `{}/{}` ({}, `{}`)".format(
        b_label, base.get("started_at_utc", ""),
        bh.get("tag", "?"), bm.get("recipe", "?"), bm.get("variant", "?"),
        bm.get("runtime", "?"), ",".join(bm.get("nodes") or []),
    ))
    lines.append("- **Candidate:** `{}` (`{}`) — harness `{}`, model `{}/{}` ({}, `{}`)".format(
        c_label, cand.get("started_at_utc", ""),
        ch.get("tag", "?"), cm.get("recipe", "?"), cm.get("variant", "?"),
        cm.get("runtime", "?"), ",".join(cm.get("nodes") or []),
    ))
    if h_diffs:
        lines.append("- **Harness diffs:** " + ", ".join("`{}`: `{}` -> `{}`".format(k, a, b) for k, a, b in h_diffs))
    if m_diffs:
        lines.append("- **Model diffs:** " + ", ".join("`{}`: `{}` -> `{}`".format(k, a, b) for k, a, b in m_diffs))
    lines.append("")

    # P0 Physics
    bp0 = base.get("results", {}).get("P0")
    cp0 = cand.get("results", {}).get("P0")
    if bp0 or cp0:
        lines.append("## P0 — Model Physics (Direct Gateway Probe)")
        lines.append("")
        lines.append("| Metric | Baseline (`{}`) | Candidate (`{}`) | Delta |".format(b_label, c_label))
        lines.append("|---|---:|---:|---|")
        for tier in ("short", "medium", "long"):
            bt = (bp0 or {}).get("speed", {}).get(tier, {})
            ct = (cp0 or {}).get("speed", {}).get(tier, {})
            if bt or ct:
                lines.append("| `{}` TTFT (ms) | {} | {} | {} |".format(
                    tier, fmt_num(bt.get("ttft_ms"), " ms", 0), fmt_num(ct.get("ttft_ms"), " ms", 0),
                    fmt_delta(bt.get("ttft_ms"), ct.get("ttft_ms"), " ms", 0, lower_is_better=True),
                ))
                lines.append("| `{}` prefill tok/s | {} | {} | {} |".format(
                    tier, fmt_num(bt.get("prefill_tok_s"), "", 1), fmt_num(ct.get("prefill_tok_s"), "", 1),
                    fmt_delta(bt.get("prefill_tok_s"), ct.get("prefill_tok_s"), " tok/s", 1, lower_is_better=False),
                ))
                lines.append("| `{}` decode tok/s | {} | {} | {} |".format(
                    tier, fmt_num(bt.get("decode_tok_s"), "", 1), fmt_num(ct.get("decode_tok_s"), "", 1),
                    fmt_delta(bt.get("decode_tok_s"), ct.get("decode_tok_s"), " tok/s", 1, lower_is_better=False),
                ))
        bt_pass = (bp0 or {}).get("tool_battery", {}).get("passed")
        bt_tot = (bp0 or {}).get("tool_battery", {}).get("total")
        ct_pass = (cp0 or {}).get("tool_battery", {}).get("passed")
        ct_tot = (cp0 or {}).get("tool_battery", {}).get("total")
        lines.append("| Tool & 1-shot Hale battery | {}/{} | {}/{} | {} |".format(
            bt_pass if bt_pass is not None else "—", bt_tot if bt_tot is not None else "—",
            ct_pass if ct_pass is not None else "—", ct_tot if ct_tot is not None else "—",
            fmt_delta(bt_pass, ct_pass, "", 0, lower_is_better=False, show_pct=False),
        ))
        lines.append("")

    # Agentic tasks T1, T2, T3
    lines.append("## T1–T3 — Agentic Depot Slices (Pinned Harness)")
    lines.append("")
    lines.append("| Task | Metric | Baseline (`{}`) | Candidate (`{}`) | Delta |".format(b_label, c_label))
    lines.append("|---|---|---:|---:|---|")

    for tid in ("T1", "T2", "T3"):
        bt = base.get("results", {}).get(tid)
        ct = cand.get("results", {}).get(tid)
        if not bt and not ct:
            continue
        bo = (bt or {}).get("oracle", {})
        co = (ct or {}).get("oracle", {})
        bm_t = (bt or {}).get("telemetry", {})
        cm_t = (ct or {}).get("telemetry", {})
        b_ok = "PASS" if bo.get("all_passed") else "FAIL"
        c_ok = "PASS" if co.get("all_passed") else "FAIL"
        lines.append("| **{}** | Oracle Pass | {} | {} | {} |".format(
            tid, b_ok if bt else "—", c_ok if ct else "—",
            "unchanged" if b_ok == c_ok else ("IMPROVED" if c_ok == "PASS" else "REGRESSED"),
        ))
        lines.append("| {} | `smoke_e2e.sh` | {}/{} | {}/{} | {} |".format(
            tid,
            bo.get("smoke_pass", "—"), bo.get("smoke_total", "—"),
            co.get("smoke_pass", "—"), co.get("smoke_total", "—"),
            fmt_delta(bo.get("smoke_pass"), co.get("smoke_pass"), "", 0, lower_is_better=False, show_pct=False),
        ))
        lines.append("| {} | Wall time (s) | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("wall_seconds"), "s", 1), fmt_num(cm_t.get("wall_seconds"), "s", 1),
            fmt_delta(bm_t.get("wall_seconds"), cm_t.get("wall_seconds"), "s", 1, lower_is_better=True),
        ))
        lines.append("| {} | Rounds | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("rounds"), "", 0), fmt_num(cm_t.get("rounds"), "", 0),
            fmt_delta(bm_t.get("rounds"), cm_t.get("rounds"), "", 0, lower_is_better=True),
        ))
        lines.append("| {} | Compile errors | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("compile_errors"), "", 0), fmt_num(cm_t.get("compile_errors"), "", 0),
            fmt_delta(bm_t.get("compile_errors"), cm_t.get("compile_errors"), "", 0, lower_is_better=True),
        ))
        lines.append("| {} | `Files::edit` misses | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("edit_misses"), "", 0), fmt_num(cm_t.get("edit_misses"), "", 0),
            fmt_delta(bm_t.get("edit_misses"), cm_t.get("edit_misses"), "", 0, lower_is_better=True),
        ))
        lines.append("| {} | `Toolchain::doc` calls | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("doc_lookups"), "", 0), fmt_num(cm_t.get("doc_lookups"), "", 0),
            fmt_delta(bm_t.get("doc_lookups"), cm_t.get("doc_lookups"), "", 0, lower_is_better=True),
        ))
        lines.append("| {} | Output tokens | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("tokens_out"), "", 0), fmt_num(cm_t.get("tokens_out"), "", 0),
            fmt_delta(bm_t.get("tokens_out"), cm_t.get("tokens_out"), "", 0, lower_is_better=True),
        ))
        lines.append("| {} | Effective tok/s | {} | {} | {} |".format(
            tid, fmt_num(bm_t.get("effective_tok_s"), "", 1), fmt_num(cm_t.get("effective_tok_s"), "", 1),
            fmt_delta(bm_t.get("effective_tok_s"), cm_t.get("effective_tok_s"), " tok/s", 1, lower_is_better=False),
        ))

    # T4 Parallel
    bt4 = base.get("results", {}).get("T4")
    ct4 = cand.get("results", {}).get("T4")
    if bt4 or ct4:
        lines.append("")
        lines.append("## T4 — Parallel 2x Batching (`T1-catalog` || `T2-backends`)")
        lines.append("")
        lines.append("| Metric | Baseline (`{}`) | Candidate (`{}`) | Delta |".format(b_label, c_label))
        lines.append("|---|---:|---:|---|")
        lines.append("| Both passed oracle | {} | {} | — |".format(
            fmt_num((bt4 or {}).get("both_passed")), fmt_num((ct4 or {}).get("both_passed"))
        ))
        lines.append("| Combined wall time (s) | {} | {} | {} |".format(
            fmt_num((bt4 or {}).get("combined_wall_seconds"), "s", 1),
            fmt_num((ct4 or {}).get("combined_wall_seconds"), "s", 1),
            fmt_delta((bt4 or {}).get("combined_wall_seconds"), (ct4 or {}).get("combined_wall_seconds"), "s", 1, lower_is_better=True),
        ))
        lines.append("| Aggregate output tok/s | {} | {} | {} |".format(
            fmt_num((bt4 or {}).get("aggregate_tok_s"), "", 1),
            fmt_num((ct4 or {}).get("aggregate_tok_s"), "", 1),
            fmt_delta((bt4 or {}).get("aggregate_tok_s"), (ct4 or {}).get("aggregate_tok_s"), " tok/s", 1, lower_is_better=False),
        ))
        for sub in ("T1", "T2"):
            bs = (bt4 or {}).get("streams", {}).get(sub, {}).get("telemetry", {})
            cs = (ct4 or {}).get("streams", {}).get(sub, {}).get("telemetry", {})
            lines.append("| `{}` stream eff. tok/s | {} | {} | {} |".format(
                sub, fmt_num(bs.get("effective_tok_s"), "", 1), fmt_num(cs.get("effective_tok_s"), "", 1),
                fmt_delta(bs.get("effective_tok_s"), cs.get("effective_tok_s"), " tok/s", 1, lower_is_better=False),
            ))

    lines.append("")
    return "\n".join(lines)


def main():
    p = argparse.ArgumentParser(description="Compare two pairing benchmark JSON scorecards.")
    p.add_argument("baseline", help="Path to baseline JSON scorecard")
    p.add_argument("candidate", help="Path to candidate JSON scorecard")
    p.add_argument("--out", default="", help="Optional path to save Markdown report")
    args = p.parse_args()

    base = load_json(args.baseline)
    cand = load_json(args.candidate)
    md = render_report(base, cand)
    print(md)
    if args.out:
        with open(args.out, "w") as f:
            f.write(md)
        print("Saved report to:", args.out, file=sys.stderr)


if __name__ == "__main__":
    main()
