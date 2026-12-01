#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

REGION="${AWS_REGION:-ap-southeast-1}"
MAX_COMMITS="${1:-3}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

# 1. Create and upload an 8-repo manifest (1 per language)
MANIFEST_FILE="/tmp/repos_8lang.json"
cat <<'JSON' > "$MANIFEST_FILE"
[
  "pallets/click",
  "ezylang/EvalEx",
  "expressjs/express",
  "colinhacks/zod",
  "tidwall/gjson",
  "BurntSushi/ripgrep",
  "AutoMapper/AutoMapper",
  "nlohmann/json"
]
JSON
aws s3 cp "$MANIFEST_FILE" "s3://${BUCKET}/manifests/repos_8lang.json"

# 2. Container command: reads its repo using AWS_BATCH_JOB_ARRAY_INDEX
CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/repos_8lang.json" /var/tmp/repos.json
REPO_SLUG=\$(python -c "import json; print(json.load(open('/var/tmp/repos.json'))[\$IDX])")
SAFE_SLUG="\${REPO_SLUG//\//-}"
WORK="/var/tmp/gba/\${SAFE_SLUG}"

echo "=== Array Child \$IDX processing \$REPO_SLUG ==="
mkdir -p "\$WORK/repos" "\$WORK/out_bugs"
python collect_repos.py --query="repo:\${REPO_SLUG}" --out_path="\$WORK/repos" --max_repos=1 --n_workers=1
python collect_bugs.py --data_path="\$WORK/repos" --results_path="\$WORK/out_bugs" --n_workers=2 --collect_passing_commits=True --max_commits=${MAX_COMMITS}

aws s3 cp "\$WORK/out_bugs/" "s3://${BUCKET}/bronze/repo=\${SAFE_SLUG}/" --recursive --exclude "data.json"
docker container prune -f || true
EOF
)

SFN_INPUT=$(jq -n \
  --arg job_name "poc-gate2-8lang" \
  --argjson array_size 8 \
  --arg cmd "$CMD_SCRIPT" \
  '{job_name: $job_name, array_size: $array_size, command: ["bash", "-c", $cmd]}')

# 3. Start Step Functions execution
EXEC_ARN=$(aws stepfunctions start-execution \
  --region "$REGION" \
  --state-machine-arn "$SFN_ARN" \
  --input "$SFN_INPUT" \
  --query 'executionArn' --output text)

echo "Started Step Functions execution: $EXEC_ARN"

# 4. Chaos test: wait for Spot EC2 instance to spin up, let it run 60s, then kill 1
echo "Waiting for Batch Spot EC2 instances to enter RUNNING state..."
VICTIM_ID="None"
for _ in $(seq 1 30); do
  VICTIM_ID=$(aws ec2 describe-instances \
    --region "$REGION" \
    --filters "Name=tag:aws:batch:compute-environment,Values=*gba-poc*" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text)
  [[ "$VICTIM_ID" != "None" && -n "$VICTIM_ID" ]] && break
  sleep 15
done

if [[ "$VICTIM_ID" != "None" && -n "$VICTIM_ID" ]]; then
  echo "Chaos test: waiting 60s before terminating Spot instance $VICTIM_ID..."
  sleep 60
  aws ec2 terminate-instances --region "$REGION" --instance-ids "$VICTIM_ID" >/dev/null
  echo "Terminated $VICTIM_ID. Batch should automatically retry affected child jobs."
else
  echo "Warning: No running Batch EC2 instance found to terminate."
fi

# 5. Poll Step Functions until completion
while true; do
  STATUS=$(aws stepfunctions describe-execution --region "$REGION" --execution-arn "$EXEC_ARN" --query 'status' --output text)
  echo "  [$(date +%H:%M:%S)] Step Functions Status: $STATUS"
  [[ "$STATUS" == "SUCCEEDED" ]] && break
  [[ "$STATUS" == "FAILED" || "$STATUS" == "TIMED_OUT" || "$STATUS" == "ABORTED" ]] && exit 1
  sleep 30
done

# 6. Verify and sync S3 Bronze locally for Parquet / DuckDB checks
echo "=== Verifying S3 Bronze output across all 8 repos ==="
aws s3 ls "s3://${BUCKET}/bronze/" --recursive --human-readable

mkdir -p "$SCRIPT_DIR/poc_gate2_out"
aws s3 sync "s3://${BUCKET}/bronze/" "$SCRIPT_DIR/poc_gate2_out/"
echo "Synced Bronze files to $SCRIPT_DIR/poc_gate2_out/"
