#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-ap-southeast-1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"

TOTAL_SILVER=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "silver/repos/" \
  --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo "0")
BRONZE_FILES=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "bronze/" \
  --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo "0")
GOLD_MANIFESTS=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "gold/" \
  --query 'length(Contents[?ends_with(Key, `benchmark_manifest.json`)])' --output text 2>/dev/null || echo "0")

echo "S3 Progress: $GOLD_MANIFESTS / $TOTAL_SILVER repos completed in gold/ (bronze JSONs: $BRONZE_FILES)"

JOB_ID=""
for ST in RUNNING RUNNABLE STARTING SUBMITTED PENDING SUCCEEDED FAILED; do
  JOB_ID=$(aws batch list-jobs \
    --region "$REGION" \
    --job-queue gba-poc-spot-queue \
    --job-status "$ST" \
    --query "jobSummaryList[?jobName=='gba-deep-errors-66-spot']|[0].jobId" \
    --output text)
  [[ -n "$JOB_ID" && "$JOB_ID" != "None" ]] && break
  JOB_ID=""
done

if [[ -n "$JOB_ID" ]]; then
  aws batch describe-jobs \
    --region "$REGION" \
    --jobs "$JOB_ID" \
    --query 'jobs[0].{JobId:jobId,Overall:status,Size:arrayProperties.size,Summary:arrayProperties.statusSummary}' \
    --output json
else
  echo "No gba-mine-100 job found yet in gba-poc-queue."
fi
