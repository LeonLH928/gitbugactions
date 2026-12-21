#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
SINCE_ISO="${1:-2023-01-01T00:00:00Z}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
TOKEN="${GITHUB_ACCESS_TOKEN:-$(gh auth token)}"

TMP_DIR="/tmp/silver_commit_check"
rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"

echo "Syncing s3://${BUCKET}/silver/repos/ to ${TMP_DIR}..."
aws s3 sync "s3://${BUCKET}/silver/repos/" "$TMP_DIR" --region "$REGION" --quiet

GITHUB_TOKEN="$TOKEN" python3 - "$TMP_DIR" "$SINCE_ISO" <<'PY'
import concurrent.futures
import glob
import json
import os
import re
import statistics
import sys
import urllib.request
import urllib.error

root = sys.argv[1]
since_iso = sys.argv[2]
token = os.environ["GITHUB_TOKEN"]

EXCLUDE = {
    "kornelski-cargo-deb.json",
    "jstemmer-go-junit-report.json",
    "GoogleCloudPlatform-app-gradle-plugin.json",
    "DevinR528-cargo-sort.json",
    "volks73-cargo-wix.json",
    "KjellKod-g3log.json",
    "aleksandr-m-gitflow-maven-plugin.json",
    "LFDT-web3j-web3j-maven-plugin.json",
    "regexident-cargo-modules.json",
    "bytecodealliance-cargo-wasi.json",
    "aklajnert-pytest-subprocess.json",
    "hexops-autogold.json",
    "Kobzol-cargo-wizard.json",
    "fluentassertions-fluentassertions.analyzers.json",
    "flyingmutant-rapid.json",
    "foresterre-cargo-msrv.json",
    "gradle-gradle-build-scan-quickstart.json",
    "inguardians-peirates.json",
    "jonringer-nix-template.json",
    "mozilla-cargo-vet.json",
}

def get_commit_count(repo_full_name: str, since: str | None = None) -> int:
    url = f"https://api.github.com/repos/{repo_full_name}/commits?per_page=1"
    if since:
        url += f"&since={since}"
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "gba-commit-check",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            link = resp.headers.get("Link", "")
            m = re.search(r'page=(\d+)>;\s*rel="last"', link)
            if m:
                return int(m.group(1))
            data = json.loads(resp.read().decode("utf-8"))
            return len(data) if isinstance(data, list) else 0
    except urllib.error.HTTPError as e:
        if e.code == 409:  # empty repo
            return 0
        return -1
    except Exception:
        return -1

targets = []
for path in sorted(glob.glob(os.path.join(root, "*.json"))):
    fname = os.path.basename(path)
    if fname in EXCLUDE:
        continue
    try:
        d = json.load(open(path))
        repo = d.get("repository")
        lang = (d.get("language") or "unknown").lower()
        if repo:
            targets.append((repo, lang, fname))
    except Exception:
        continue

def inspect(item):
    repo, lang, fname = item
    total = get_commit_count(repo)
    recent = get_commit_count(repo, since=since_iso)
    return (repo, lang, total, recent)

results = []
with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
    for res in ex.map(inspect, targets):
        results.append(res)

results.sort(key=lambda x: x[3], reverse=True)

print(f"\n{'Repository':<46} {'Lang':<11} {'Total':>8} {'Since ' + since_iso[:10]:>16}")
print("-" * 85)
for repo, lang, total, recent in results:
    t_str = str(total) if total >= 0 else "ERR"
    r_str = str(recent) if recent >= 0 else "ERR"
    print(f"{repo[:45]:<46} {lang:<11} {t_str:>8} {r_str:>16}")

valid_tot = [r[2] for r in results if r[2] >= 0]
valid_rec = [r[3] for r in results if r[3] >= 0]
print("-" * 85)
print(f"Repos checked: {len(results)} (excluded {len(EXCLUDE)})")
if valid_tot:
    print(
        f"Total commits      -> min: {min(valid_tot)} | median: {int(statistics.median(valid_tot))} | "
        f"max: {max(valid_tot)} | sum: {sum(valid_tot)}"
    )
if valid_rec:
    s_rec = sorted(valid_rec)
    p75 = s_rec[int(len(s_rec) * 0.75)]
    p90 = s_rec[int(len(s_rec) * 0.90)]
    print(
        f"Since {since_iso[:10]} -> min: {min(valid_rec)} | median: {int(statistics.median(valid_rec))} | "
        f"p75: {p75} | p90: {p90} | max: {max(valid_rec)} | sum: {sum(valid_rec)}"
    )
PY
