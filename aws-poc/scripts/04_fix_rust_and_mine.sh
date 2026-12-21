#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_RUST_REPOS="${1:-13}"
MAX_COMMITS="${2:-100}"
N_EXECUTIONS="${3:-5}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

MAIN_QUERY="cargo OR rust language:rust stars:100..2000 pushed:>2024-01-01 size:<50000"
jq -n --arg main_query "$MAIN_QUERY" '{main_query: $main_query}' > /tmp/rust_only_shard.json
aws s3 cp /tmp/rust_only_shard.json "s3://${BUCKET}/manifests/rust_only_shard.json"
echo "Uploaded rust_only_shard.json"

echo "=== Running Phase A (Rust-only discovery) ==="
CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
aws s3 cp "s3://${BUCKET}/manifests/rust_only_shard.json" /var/tmp/rust_shard.json
WORK="/var/tmp/gba/discover_rust"
mkdir -p "\$WORK/repos"

if [[ "\${AWS_BATCH_JOB_ARRAY_INDEX:-0}" == "0" ]]; then
  MAIN_Q=\$(python -c "import json; print(json.load(open('/var/tmp/rust_shard.json'))['main_query'])")
  python collect_repos.py --query="\$MAIN_Q" --out_path="\$WORK/repos" --max_repos=${MAX_RUST_REPOS} --n_workers=4 --enable_cleanup=True --cleanup_interval=20
  aws s3 cp "\$WORK/repos/" "s3://${BUCKET}/silver/repos/" --recursive
fi

docker container prune -f || true
EOF
)

SFN_INPUT=$(jq -n --arg name "gba-discover-rust" --argjson size 2 --arg cmd "$CMD_SCRIPT" \
  '{job_name: $name, array_size: $size, command: ["bash", "-c", $cmd]}')

EXEC_ARN=$(aws stepfunctions start-execution --region "$REGION" --state-machine-arn "$SFN_ARN" --input "$SFN_INPUT" --query 'executionArn' --output text)
echo "Rust discovery started: $EXEC_ARN"

while true; do
  STATUS=$(aws stepfunctions describe-execution --region "$REGION" --execution-arn "$EXEC_ARN" --query 'status' --output text || echo "RETRY")
  echo "  [$(date +%H:%M:%S)] Rust Discovery Status: $STATUS"
  [[ "$STATUS" == "SUCCEEDED" ]] && break
  [[ "$STATUS" == "FAILED" || "$STATUS" == "TIMED_OUT" || "$STATUS" == "ABORTED" ]] && { echo "Rust discovery failed!"; exit 1; }
  sleep 30
done

TOTAL_SILVER=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "silver/repos/" \
  --query 'length(Contents[?ends_with(Key, `.json`)])' --output text)
echo "=== Rust discovery done. Total verified repos in silver/repos/: $TOTAL_SILVER ==="

if [[ "$MAX_COMMITS" -gt 0 ]]; then
  echo "=== Launching Phase B (04_mine_100.sh) ==="
  "$SCRIPT_DIR/04_mine_100.sh" "$MAX_COMMITS" "$N_EXECUTIONS"
fi
