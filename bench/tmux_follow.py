#!/usr/bin/env python3
"""Auto-attach a tmux session's wand TUI to each active task of a running depot/bench evaluation."""
import argparse
import glob
import json
import os
import subprocess
import sys
import time

BENCH_ROOT = os.path.dirname(os.path.abspath(__file__))
WORK_ROOT = os.path.join(BENCH_ROOT, "work")
RESULTS_ROOT = os.path.join(BENCH_ROOT, "results")
PINNED_ROOT = os.path.join(BENCH_ROOT, "pinned")


def pid_alive(pid):
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def find_live_agents(run_work_dir):
    """Return dict task_name -> (work_dir, agents_dir, agent_id, pid)."""
    live = {}
    if not os.path.isdir(run_work_dir):
        return live
    for task_dir in sorted(glob.glob(os.path.join(run_work_dir, "*"))):
        if not os.path.isdir(task_dir):
            continue
        tname = os.path.basename(task_dir)
        agents_dir = os.path.join(task_dir, ".bench-agents")
        for aj in sorted(glob.glob(os.path.join(agents_dir, "*", "agent.json"))):
            try:
                with open(aj, "r") as f:
                    d = json.load(f)
                pid = d.get("pid") or 0
                ended = d.get("ended") or ""
                is_ended = bool(ended) and not ended.startswith("1970-01-01")
                if not is_ended and pid_alive(pid):
                    live[tname] = (task_dir, agents_dir, d.get("id") or os.path.basename(os.path.dirname(aj)), pid)
            except Exception:
                pass
    return live


def tmux(args):
    return subprocess.run(["tmux"] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def quit_wand_in_pane(pane):
    tmux(["send-keys", "-t", pane, "C-c"])
    time.sleep(0.25)
    tmux(["send-keys", "-t", pane, "C-c"])
    time.sleep(0.6)


def attach_pane(pane, wand_bin, task_dir, agents_dir, agent_id):
    cmd = "cd {} && WAND_AGENTS_DIR={} {} {}".format(task_dir, agents_dir, wand_bin, agent_id)
    tmux(["send-keys", "-t", pane, cmd, "Enter"])


def run_finished(run_id):
    p = os.path.join(RESULTS_ROOT, run_id + ".json")
    if not os.path.exists(p):
        return False
    try:
        with open(p, "r") as f:
            d = json.load(f)
        return bool(d.get("finished_at_utc"))
    except Exception:
        return False


def main():
    p = argparse.ArgumentParser(description="Follow a running depot/bench evaluation live in tmux.")
    p.add_argument("--run-id", required=True)
    p.add_argument("--harness", required=True)
    p.add_argument("--session", default="wand-58")
    p.add_argument("--already-attached", default="", help="Agent ID already attached in pane 0")
    p.add_argument("--max-seconds", type=int, default=5400)
    args = p.parse_args()

    wand_bin = os.path.join(PINNED_ROOT, args.harness, "bin", "wand")
    run_work = os.path.join(WORK_ROOT, args.run_id)
    pane0 = args.session + ":0.0"

    current_single = args.already_attached
    t4_attached = False
    t0 = time.monotonic()

    print("Following run {} in tmux session {} (already={})".format(
        args.run_id, args.session, current_single or "none"
    ), flush=True)

    while (time.monotonic() - t0) < args.max_seconds:
        live = find_live_agents(run_work)

        # Parallel T4: split into two side-by-side panes once both T4_T1 and T4_T2 are live
        if "T4_T1" in live and "T4_T2" in live and not t4_attached:
            print("Switching {} to side-by-side T4 (T4_T1 || T4_T2)...".format(args.session), flush=True)
            if current_single:
                quit_wand_in_pane(pane0)
            # Ensure second pane exists
            panes = tmux(["list-panes", "-t", args.session + ":0"]).stdout.decode("utf-8", errors="replace").splitlines()
            if len(panes) < 2:
                tmux(["split-window", "-h", "-t", pane0])
                time.sleep(0.5)
            d1, a1, id1, _ = live["T4_T1"]
            d2, a2, id2, _ = live["T4_T2"]
            attach_pane(args.session + ":0.0", wand_bin, d1, a1, id1)
            attach_pane(args.session + ":0.1", wand_bin, d2, a2, id2)
            t4_attached = True
            current_single = id1
        elif not t4_attached:
            for tname in ("T1", "T2", "T3"):
                if tname in live:
                    td, ad, aid, _ = live[tname]
                    if aid != current_single:
                        print("Switching {} -> {} ({})...".format(pane0, tname, aid), flush=True)
                        if current_single:
                            quit_wand_in_pane(pane0)
                        attach_pane(pane0, wand_bin, td, ad, aid)
                        current_single = aid
                    break

        if run_finished(args.run_id) and not live:
            if current_single:
                quit_wand_in_pane(pane0)
            md_path = os.path.join(RESULTS_ROOT, args.run_id + ".md")
            if os.path.exists(md_path):
                tmux(["send-keys", "-t", pane0, "cat " + md_path, "Enter"])
            print("Run {} finished; follower closed TUI cleanly.".format(args.run_id), flush=True)
            break
        time.sleep(2.0)


if __name__ == "__main__":
    main()
