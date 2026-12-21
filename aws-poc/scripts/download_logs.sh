#!/usr/bin/env bash
set -euo pipefail

REGION="ap-southeast-1"
JOB_ID="f70a188e-8cd2-4973-aa67-faab9a2cc3a3"
LOG_GROUP="/aws/batch/gba-poc"
OUT_DIR="/tmp/failed_logs"
INDICES=(10 17 21 27 41 62)

mkdir -p "$OUT_DIR"

# 1. Fetch job metadata (logStreamName + statusReason) for the 6 failed children
CHILD_IDS=()
for IDX in "${INDICES[@]}"; do
  CHILD_IDS+=("${JOB_ID}:${IDX}")
done

aws batch describe-jobs \
  --region "$REGION" \
  --jobs "${CHILD_IDS[@]}" \
  --output json > "${OUT_DIR}/jobs_meta.json"

# 2. Download full paginated logs and summarize each repo
python3 - "$OUT_DIR" "$LOG_GROUP" "$REGION" <<'PY'
import json, os, subprocess, sys

out_dir, log_group, region = sys.argv[1], sys.argv[2], sys.argv[3]
meta = json.load(open(os.path.join(out_dir, "jobs_meta.json")))["jobs"]

repos = ["silver/repos/TheAlgorithms-Rust.json","silver/repos/crossterm-rs-crossterm.json","silver/repos/firsttris-vscode-jest-runner.json","silver/repos/graphql-rust-juniper.json","silver/repos/nholthaus-units.json","silver/repos/watchexec-cargo-watch.json"]

print(f"{'Idx':<4} {'Repository':<42} {'Lines':>7} {'Accepted':>8} {'Status Reason'}")
print("-" * 105)

for job in sorted(meta, key=lambda j: j["arrayProperties"]["index"]):
    idx = job["arrayProperties"]["index"]
    repo_key = repos[idx] if idx < len(repos) else f"index_{idx}"
    slug = os.path.basename(repo_key).replace(".json", "")
    reason = job.get("statusReason", "N/A")
    stream = (job.get("container") or {}).get("logStreamName")

    log_file = os.path.join(out_dir, f"idx_{idx}_{slug}.log")
    lines = []

    if stream:
        token = None
        while True:
            cmd = [
                "aws", "logs", "get-log-events",
                "--region", region,
                "--log-group-name", log_group,
                "--log-stream-name", stream,
                "--start-from-head",
                "--output", "json",
            ]
            if token:
                cmd += ["--next-token", token]
            res = json.loads(subprocess.check_output(cmd, text=True))
            events = res.get("events", [])
            for ev in events:
                lines.append(ev["message"])
            next_token = res.get("nextForwardToken")
            if not events or next_token == token:
                break
            token = next_token

        with open(log_file, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")

    accepted = sum(1 for ln in lines if "ACCEPTED:" in ln)
    print(f"{idx:<4} {slug[:41]:<42} {len(lines):>7} {accepted:>8} {reason[:38]}")

print(f"\nFull logs saved to: {out_dir}/")
PY
