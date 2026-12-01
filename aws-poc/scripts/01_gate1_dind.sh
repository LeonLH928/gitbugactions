#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

REGION="${AWS_REGION:-ap-southeast-1}"
REPO_SLUG="${1:-psf/requests}"
MAX_COMMITS="${2:-3}"
SAFE_SLUG="${REPO_SLUG//\//-}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
QUEUE="$(terraform -chdir="$INFRA_DIR" output -raw job_queue_name)"
JOB_DEF="$(terraform -chdir="$INFRA_DIR" output -raw job_definition_name)"

CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
mkdir -p /var/tmp/gba/repos /var/tmp/gba/out_bugs

# Background peak-memory sampler (samples host RAM every 5s)
PEAK_FILE=/var/tmp/gba/peak_mem_mb.txt
echo 0 > "\$PEAK_FILE"
(
  while true; do
    USED_MB=$(awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{printf "%d", (t-a)/1024}' /proc/meminfo)
    PREV_MAX=\$(cat "\$PEAK_FILE" 2>/dev/null || echo 0)
    if [ "\$USED_MB" -gt "\$PREV_MAX" ]; then
      echo "\$USED_MB" > "\$PEAK_FILE"
    fi
    sleep 5
  done
) &
MONITOR_PID=\$!
trap 'kill \$MONITOR_PID 2>/dev/null || true' EXIT

python collect_repos.py --query="repo:${REPO_SLUG}" --out_path=/var/tmp/gba/repos --max_repos=1 --n_workers=1
python collect_bugs.py --data_path=/var/tmp/gba/repos --results_path=/var/tmp/gba/out_bugs --n_workers=2 --collect_passing_commits=True --max_commits=${MAX_COMMITS}

aws s3 cp /var/tmp/gba/out_bugs/ "s3://${BUCKET}/bronze/repo=${SAFE_SLUG}/" --recursive --exclude "data.json"

echo "=== Gate 1 Telemetry ==="
echo "Peak Host RAM Used: \$(cat "\$PEAK_FILE") MB"
df -h /var/tmp
docker container prune -f || true
EOF
)

OVERRIDES=$(jq -n --arg cmd "$CMD_SCRIPT" '{command: ["bash", "-c", $cmd]}')

JOB_ID=$(aws batch submit-job \
  --region "$REGION" \
  --job-name "poc-gate1-${SAFE_SLUG}" \
  --job-queue "$QUEUE" \
  --job-definition "$JOB_DEF" \
  --container-overrides "$OVERRIDES" \
  --query 'jobId' --output text)

echo "Submitted Gate 1 job: $JOB_ID (repo=$REPO_SLUG, max_commits=$MAX_COMMITS)"

while true; do
  INFO=$(aws batch describe-jobs --region "$REGION" --jobs "$JOB_ID" --query 'jobs[0].{status:status,reason:statusReason}')
  STATUS=$(echo "$INFO" | jq -r '.status')
  echo "  [$(date +%H:%M:%S)] Status: $STATUS"
  [[ "$STATUS" == "SUCCEEDED" ]] && break
  [[ "$STATUS" == "FAILED" ]] && { echo "FAILED: $(echo "$INFO" | jq -r '.reason')"; exit 1; }
  sleep 20
done

echo "=== Verifying S3 Bronze output ==="
aws s3 ls "s3://${BUCKET}/bronze/repo=${SAFE_SLUG}/" --human-readable
