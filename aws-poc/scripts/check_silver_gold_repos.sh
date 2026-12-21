#!/usr/bin/env bash
set -euo pipefail

BUCKET=$(terraform -chdir=aws-poc/infra output -raw bucket_name)
mkdir -p /tmp/silver_check
aws s3 sync "s3://${BUCKET}/silver/repos/" /tmp/silver_check --quiet

aws s3 ls "s3://${BUCKET}/gold/" --recursive | python3 -c '
import glob, json, os, re, sys
from collections import Counter

gold_all, gold_bugs = set(), set()
for line in sys.stdin:
    parts = line.split()
    if len(parts) < 4:
        continue
    key = parts[3]
    m = re.search(r"repo=([^/]+)/", key)
    if not m:
        continue
    repo = m.group(1)
    if key.endswith("benchmark_manifest.json"):
        gold_all.add(repo)
    elif key.endswith(".json"):
        gold_bugs.add(repo)

silver_lang, gold_lang, bugs_lang = Counter(), Counter(), Counter()
missing = []

for p in sorted(glob.glob("/tmp/silver_check/*.json")):
    repo = os.path.splitext(os.path.basename(p))[0]
    lang = json.load(open(p)).get("language") or "Unknown"
    silver_lang[lang] += 1
    if repo in gold_all:
        gold_lang[lang] += 1
    else:
        missing.append((lang, repo))
    if repo in gold_bugs:
        bugs_lang[lang] += 1

print(f"{'\''Language'\'':<15} {'\''Silver'\'':>7} {'\''Gold(All)'\'':>10} {'\''Gold(Bugs)'\'':>11} {'\''Missing'\'':>8}")
print("-" * 55)
for lang, cnt in silver_lang.most_common():
    g, b = gold_lang[lang], bugs_lang[lang]
    print(f"{lang:<15} {cnt:>7} {g:>10} {b:>11} {cnt - g:>8}")
print("-" * 55)
print(f"{'\''TOTAL'\'':<15} {sum(silver_lang.values()):>7} {sum(gold_lang.values()):>10} {sum(bugs_lang.values()):>11} {len(missing):>8}")
print("\nMissing repos:")
for lang, repo in missing:
    print(f"  [{lang}] {repo}")
'
