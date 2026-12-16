#!/bin/sh
# Self-verifying CI gate for the Hale Agent Handbook (v3.5 · Hale 0.46.0).
# Verifies:
#   1. index.json schema, paths, relative markdown links, and hat token budgets
#   2. Every recipe seed passes `hale check`, `hale check --units`, `hale check --matrix`,
#      `hale test`, `hale verify` (0 findings), `hale fmt --check`, and `hale fleet check`
set -eu

DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
HALE_BIN="${HALE_BIN:-hale}"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"
if [ ! -x "$PYTHON_BIN" ]; then
    PYTHON_BIN="python3"
fi

echo "=== Verifying Hale Agent Handbook ($DIR) ==="
"$HALE_BIN" --version

"$PYTHON_BIN" - "$DIR" "$HALE_BIN" <<'PY'
import json
import math
import os
import re
import subprocess
import sys

root = sys.argv[1]
hale = sys.argv[2]

with open(os.path.join(root, "index.json"), "r", encoding="utf-8") as f:
    manifest = json.load(f)

errors = []

def run(cmd):
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        errors.append("CMD FAILED: {}\n{}".format(" ".join(cmd), res.stdout.strip()))
        return False, res.stdout
    return True, res.stdout

# 1. Verify all files exist + hat token budgets
def approx_tokens(text):
    return math.ceil(len(text) / 4.0)

def extract_fenced(text):
    m = re.search(r"```markdown\n(.*?)\n```", text, re.S)
    return m.group(1) if m else text

print("\n[1/4] Checking manifest paths & hat token budgets...")
check_md_files = [os.path.join(root, manifest["root"])]
readme_path = os.path.join(root, "README.md")
if os.path.isfile(readme_path):
    check_md_files.append(readme_path)
for hat in manifest.get("hats", []):
    p = os.path.join(root, hat["path"])
    if not os.path.isfile(p):
        errors.append("Missing hat file: " + hat["path"])
        continue
    check_md_files.append(p)
    raw = open(p, "r", encoding="utf-8").read()
    body = extract_fenced(raw) if hat.get("extract_fenced_block") else raw
    toks = approx_tokens(body)
    words = len(body.split())
    limit = hat.get("max_approx_tokens", 1600)
    status = "OK" if toks <= limit else "OVER BUDGET"
    print("  hat %-14s  ~%4d tok (%4d words, %5d bytes)  [limit %d] %s" % (
        hat["id"], toks, words, len(body.encode("utf-8")), limit, status
    ))
    if toks > limit:
        errors.append("Hat {} exceeds token budget: ~{} > {}".format(hat["id"], toks, limit))

for topic in manifest.get("topics", []):
    p = os.path.join(root, topic["path"])
    if not os.path.isfile(p):
        errors.append("Missing topic file: " + topic["path"])
        continue
    check_md_files.append(p)
    raw = open(p, "r", encoding="utf-8").read()
    print("  topic %-22s  ~%4d tok (%5d bytes)" % (topic["id"], approx_tokens(raw), len(raw.encode("utf-8"))))

# 2. Verify all relative markdown links across handbook docs
print("\n[2/4] Checking relative markdown links...")
link_re = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
checked_links = 0
for md_path in check_md_files:
    txt = open(md_path, "r", encoding="utf-8").read()
    # Ignore code blocks
    cleaned = re.sub(r"```.*?```", "", txt, flags=re.S)
    base = os.path.dirname(md_path)
    for target in link_re.findall(cleaned):
        if target.startswith(("http://", "https://", "#", "mailto:")):
            continue
        target_path = target.split("#", 1)[0]
        full = os.path.normpath(os.path.join(base, target_path))
        checked_links += 1
        if not os.path.exists(full):
            errors.append("Broken link in {}: -> {}".format(os.path.relpath(md_path, root), target))
print("  Checked %d relative links." % checked_links)

# 3. Verify all recipes with hale check / test / verify / fmt --check / fleet check
print("\n[3/4] Compiling, testing, verifying & formatting all recipes...")
for rec in manifest.get("recipes", []):
    rid = rec["id"]
    rec_path = os.path.join(root, rec["path"])
    ok_fmt, _ = run([hale, "fmt", "--check", rec_path])
    for seed in rec.get("check_seeds", []):
        run([hale, "check", os.path.join(root, seed)])
    for seed in rec.get("test_seeds", []):
        run([hale, "test", os.path.join(root, seed)])
    for seed in rec.get("verify_seeds", []):
        run([hale, "verify", os.path.join(root, seed)])
    for seed in rec.get("units_seeds", []):
        ok_u, out_u = run([hale, "check", "--units", os.path.join(root, seed)])
        if ok_u and "no quantity is declared" in out_u:
            errors.append("Expected unit/range/distinct declarations in " + seed)
    if rec.get("matrix_root"):
        run([hale, "check", "--matrix", os.path.join(root, rec["matrix_root"])])
    if rec.get("fleet_seed"):
        run([hale, "fleet", "check", os.path.join(root, rec["fleet_seed"])])
    print("  recipe %-10s  fmt=%s check=%d test=%d verify=%d units=%d matrix=%s fleet=%s" % (
        rid,
        "ok" if ok_fmt else "FAIL",
        len(rec.get("check_seeds", [])),
        len(rec.get("test_seeds", [])),
        len(rec.get("verify_seeds", [])),
        len(rec.get("units_seeds", [])),
        "yes" if rec.get("matrix_root") else "no",
        "yes" if rec.get("fleet_seed") else "no",
    ))

# 4. Summary
print("\n[4/4] Gate summary:")
if errors:
    for e in errors:
        print("FAIL:", e, file=sys.stderr)
    sys.exit(1)
print("ALL HANDBOOK GATES GREEN (v%s · Hale %s)" % (manifest["handbook_version"], manifest["hale_version"]))
PY
