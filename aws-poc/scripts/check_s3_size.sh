#!/usr/bin/env bash
set -euo pipefail

INFRA_DIR="aws-poc/infra"
REGION="${AWS_REGION:-ap-southeast-1}"
BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"

echo "=== S3 Footprint for s3://${BUCKET} ==="
printf "%-15s %10s %14s %10s\n" "PREFIX" "OBJECTS" "SIZE_MB" "SIZE_GB"
printf "%-15s %10s %14s %10s\n" "---------------" "----------" "--------------" "----------"

for PREFIX in "silver/" "bronze/" "gold/" "manifests/" ""; do
  LABEL="${PREFIX:-TOTAL_BUCKET}"
  STATS=$(aws s3 ls "s3://${BUCKET}/${PREFIX}" --region "$REGION" --recursive --summarize | tail -n 2)
  COUNT=$(echo "$STATS" | awk '/Total Objects:/ {print $3}')
  BYTES=$(echo "$STATS" | awk '/Total Size:/ {print $3}')
  COUNT="${COUNT:-0}"
  BYTES="${BYTES:-0}"
  MB=$(awk "BEGIN {printf \"%.2f\", ${BYTES}/1048576}")
  GB=$(awk "BEGIN {printf \"%.3f\", ${BYTES}/1073741824}")
  printf "%-15s %10s %11s MB %7s GB\n" "$LABEL" "$COUNT" "$MB" "$GB"
done

echo ""
echo "=== Local Free Disk Space (current directory) ==="
df -h .
