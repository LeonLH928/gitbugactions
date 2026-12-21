#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-ap-southeast-1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"

TMP_DIR="/tmp/gold_verify"
rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"

echo "Syncing s3://${BUCKET}/gold to ${TMP_DIR}..."
aws s3 sync "s3://${BUCKET}/gold" "$TMP_DIR" --region "$REGION" --quiet

python3 - "$TMP_DIR" <<'EOF'
import glob, json, os, sys
from collections import Counter

root = sys.argv[1]
repo_dirs = sorted(glob.glob(os.path.join(root, "repo=*")))

totals = Counter()
empty_repos = []
valid_repos = []
errors = []

print(f"{'Repo':<46} {'Total':>6} {'PASS':>5} {'A':>4} {'B':>4} {'C':>4} {'D':>4} {'E':>4}  Status")
print("-" * 98)

for d in repo_dirs:
    repo = os.path.basename(d).replace("repo=", "", 1)
    manifest_path = os.path.join(d, "benchmark_manifest.json")
    data_files = [p for p in glob.glob(os.path.join(d, "*.json")) if not p.endswith("benchmark_manifest.json")]

    if not os.path.exists(manifest_path):
        errors.append((repo, "Missing benchmark_manifest.json"))
        print(f"{repo:<46} {'-':>6} {'-':>5} {'-':>4} {'-':>4} {'-':>4} {'-':>4} {'-':>4}  ERROR: no manifest")
        continue

    try:
        m = json.load(open(manifest_path))
    except Exception as e:
        errors.append((repo, f"Corrupt manifest JSON: {e}"))
        print(f"{repo:<46} {'-':>6} {'-':>5} {'-':>4} {'-':>4} {'-':>4} {'-':>4} {'-':>4}  ERROR: corrupt manifest")
        continue

    total = m.get("total_instances", 0)
    dist = m.get("type_distribution", {})
    p = dist.get("PASS", 0)
    a = dist.get("TYPE_A", 0)
    b = dist.get("TYPE_B", 0)
    c = dist.get("TYPE_C", 0)
    dd = dist.get("TYPE_D", 0)
    e = dist.get("TYPE_E", 0)

    status = "OK"
    if total == 0:
        empty_repos.append(repo)
        status = "EMPTY (0 survived)"
        if data_files:
            status = "WARN: 0 instances but data file exists"
            errors.append((repo, status))
    else:
        valid_repos.append(repo)
        if not data_files:
            status = "ERROR: missing data JSON"
            errors.append((repo, status))
        else:
            try:
                raw = open(data_files[0]).read().strip()
                # Supports both JSON array/object and JSONL formats
                if raw.startswith("[") or raw.startswith("{"):
                    obj = json.loads(raw)
                    rec_cnt = len(obj) if isinstance(obj, (list, dict)) else 1
                else:
                    rec_cnt = sum(1 for line in raw.splitlines() if line.strip())
                status = f"OK ({rec_cnt} records)"
            except Exception as ex:
                status = f"ERROR: corrupt data JSON ({ex})"
                errors.append((repo, status))

    totals["total"] += total
    totals["PASS"] += p
    totals["TYPE_A"] += a
    totals["TYPE_B"] += b
    totals["TYPE_C"] += c
    totals["TYPE_D"] += dd
    totals["TYPE_E"] += e

    print(f"{repo[:45]:<46} {total:>6} {p:>5} {a:>4} {b:>4} {c:>4} {dd:>4} {e:>4}  {status}")

print("-" * 98)
print(
    f"{'TOTAL (' + str(len(repo_dirs)) + ' repos)':<46} "
    f"{totals['total']:>6} {totals['PASS']:>5} {totals['TYPE_A']:>4} "
    f"{totals['TYPE_B']:>4} {totals['TYPE_C']:>4} {totals['TYPE_D']:>4} {totals['TYPE_E']:>4}"
)
print(f"\nValid repos (>0 instances): {len(valid_repos)} | Empty repos (0 instances): {len(empty_repos)} | Errors: {len(errors)}")
if errors:
    print("\nIssues found:")
    for r, msg in errors:
        print(f"  - {r}: {msg}")
    sys.exit(1)
EOF
