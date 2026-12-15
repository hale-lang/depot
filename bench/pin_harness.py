#!/usr/bin/env python3
"""Pin a wand + hale + hat + depot harness snapshot for controlled (harness, model) pairing evals."""
import argparse
import datetime
import hashlib
import json
import os
import shutil
import subprocess
import sys

DEPOT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BENCH_ROOT = os.path.dirname(os.path.abspath(__file__))
PINNED_ROOT = os.path.join(BENCH_ROOT, "pinned")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def run_out(cmd, cwd=None):
    res = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode != 0:
        return ""
    return res.stdout.decode("utf-8", errors="replace").strip()


def main():
    p = argparse.ArgumentParser(description="Pin current wand/hale/hat harness binaries and metadata.")
    p.add_argument("--tag", default="", help="Pin tag name (default: wand-<git_short>)")
    p.add_argument("--wand-bin-dir", default=os.path.expanduser("~/.local/bin"))
    p.add_argument("--wand-repo", default=os.path.join(os.path.dirname(DEPOT_ROOT), "wand"))
    p.add_argument("--hale-bin", default=os.path.expanduser("~/.local/bin/hale"))
    p.add_argument("--hale-real-bin", default=os.path.expanduser("~/.hale/bin/hale"))
    args = p.parse_args()

    wand_sha = run_out(["git", "-C", args.wand_repo, "rev-parse", "--short", "HEAD"]) or "unknown"
    wand_full = run_out(["git", "-C", args.wand_repo, "rev-parse", "HEAD"]) or "unknown"
    depot_sha = run_out(["git", "-C", DEPOT_ROOT, "rev-parse", "--short", "HEAD"]) or "unknown"
    depot_full = run_out(["git", "-C", DEPOT_ROOT, "rev-parse", "HEAD"]) or "unknown"
    hale_ver = run_out([args.hale_bin, "--version"]).splitlines()[0] if os.path.exists(args.hale_bin) else "unknown"

    tag = args.tag or ("wand-" + wand_sha)
    dest = os.path.join(PINNED_ROOT, tag)
    bin_dest = os.path.join(dest, "bin")
    os.makedirs(bin_dest, exist_ok=True)

    bins = {}
    for name in ("wand", "wand-agent", "wand-legs"):
        src = os.path.join(args.wand_bin_dir, name)
        if not os.path.exists(src):
            print("ERROR: missing binary:", src, file=sys.stderr)
            sys.exit(1)
        dst = os.path.join(bin_dest, name)
        shutil.copy2(src, dst)
        bins[name] = {
            "path": dst,
            "source": src,
            "sha256": sha256_file(dst),
            "bytes": os.path.getsize(dst),
            "mtime_utc": datetime.datetime.utcfromtimestamp(os.path.getmtime(src)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }

    hat_src = os.path.join(args.wand_repo, "hands", "primer", "hat.md")
    hat_info = {"name": "hale", "source": hat_src}
    if os.path.exists(hat_src):
        hat_dst = os.path.join(dest, "hale-hat.md")
        shutil.copy2(hat_src, hat_dst)
        hat_info["sha256"] = sha256_file(hat_dst)
        hat_info["bytes"] = os.path.getsize(hat_dst)

    hale_info = {
        "wrapper": args.hale_bin,
        "binary": args.hale_real_bin,
        "version": hale_ver,
        "sha256": sha256_file(args.hale_real_bin) if os.path.exists(args.hale_real_bin) else "",
    }

    depot_tar = os.path.join(dest, "depot-" + depot_sha + ".tar")
    subprocess.run(
        ["git", "-C", DEPOT_ROOT, "archive", "--format=tar", depot_full, "-o", depot_tar],
        check=True,
    )
    depot_tar_sha = sha256_file(depot_tar)

    manifest = {
        "tag": tag,
        "pinned_at_utc": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
        "harness": {
            "name": "wand",
            "git_short": wand_sha,
            "git_commit": wand_full,
            "binaries": bins,
            "hat": hat_info,
        },
        "toolchain": hale_info,
        "depot": {
            "root": DEPOT_ROOT,
            "git_short": depot_sha,
            "git_commit": depot_full,
            "snapshot_tar": depot_tar,
            "snapshot_sha256": depot_tar_sha,
        },
    }
    manifest_path = os.path.join(dest, "manifest.json")
    with open(manifest_path, "w") as f:
        json.dump(manifest, f, indent=2, sort_keys=True)
        f.write("\n")

    print("Pinned harness:", tag)
    print("  manifest:", manifest_path)
    print("  wand-agent sha256:", bins["wand-agent"]["sha256"][:16])
    print("  hale:", hale_ver, hale_info["sha256"][:16])
    print("  hat (hale):", hat_info.get("bytes", 0), "bytes", hat_info.get("sha256", "")[:16])
    print("  depot:", depot_sha)


if __name__ == "__main__":
    main()
