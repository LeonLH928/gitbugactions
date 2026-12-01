#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-ap-southeast-1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

echo "============================================================"
echo " 1. EC2 vCPU QUOTAS ($REGION)"
echo "============================================================"
aws service-quotas get-service-quota \
  --region "$REGION" \
  --service-code ec2 \
  --quota-code L-34B43A08 \
  --query 'Quota.{Quota:QuotaName,Limit_vCPUs:Value}' \
  --output table

aws service-quotas get-service-quota \
  --region "$REGION" \
  --service-code ec2 \
  --quota-code L-1216C47A \
  --query 'Quota.{Quota:QuotaName,Limit_vCPUs:Value}' \
  --output table

echo ""
echo "============================================================"
echo " 2. LIVE SPOT PRICES ($REGION, Linux/UNIX)"
echo "============================================================"
START_ISO=$(date -u -d "1 hour ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-1H +"%Y-%m-%dT%H:%M:%SZ")
aws ec2 describe-spot-price-history \
  --region "$REGION" \
  --instance-types m5.2xlarge m5a.2xlarge m6i.2xlarge m6a.2xlarge c5.2xlarge c6i.2xlarge c6a.2xlarge \
  --product-descriptions "Linux/UNIX" \
  --start-time "$START_ISO" \
  --query 'SpotPriceHistory[*].{Type:InstanceType,AZ:AvailabilityZone,USD_Per_Hr:SpotPrice,Time:Timestamp}' \
  --output table

echo ""
echo "============================================================"
echo " 3. ACTUAL SPEND BY SERVICE (Cost Explorer - Last 7 Days)"
echo "============================================================"
# Note: Cost Explorer (ce) always queries us-east-1; each API call costs $0.01
CE_START=$(date -u -d "7 days ago" +"%Y-%m-%d" 2>/dev/null || date -u -v-7d +"%Y-%m-%d")
CE_END=$(date -u -d "tomorrow" +"%Y-%m-%d" 2>/dev/null || date -u -v+1d +"%Y-%m-%d")

if aws ce get-cost-and-usage \
  --region us-east-1 \
  --time-period "Start=${CE_START},End=${CE_END}" \
  --granularity MONTHLY \
  --metrics UnblendedCost \
  --group-by Type=DIMENSION,Key=SERVICE \
  --query 'ResultsByTime[0].Groups[?Metrics.UnblendedCost.Amount!=`0`].{Service:Keys[0],Cost_USD:Metrics.UnblendedCost.Amount}' \
  --output table 2>/dev/null; then
  :
else
  echo "Cost Explorer is not enabled yet (enable it once in Billing Console -> Cost Explorer)."
fi

echo ""
echo "============================================================"
echo " 4. CURRENT LIVE STORAGE & LOG FOOTPRINT ($REGION)"
echo "============================================================"
BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name 2>/dev/null || true)"
if [[ -n "$BUCKET" ]]; then
  echo "S3 Bucket ($BUCKET):"
  aws s3 ls "s3://${BUCKET}/" --recursive --human-readable --summarize | tail -n 2
fi

echo "Active EBS Volumes attached to running Batch instances:"
aws ec2 describe-volumes \
  --region "$REGION" \
  --filters "Name=status,Values=in-use" \
  --query 'Volumes[].{VolumeId:VolumeId,Size_GiB:Size,Type:VolumeType,State:State}' \
  --output table

echo "CloudWatch Log Group (/aws/batch/gba-poc):"
aws logs describe-log-groups \
  --region "$REGION" \
  --log-group-name-prefix "/aws/batch/gba-poc" \
  --query 'logGroups[].{LogGroup:logGroupName,Stored_Bytes:storedBytes,Retention_Days:retentionInDays}' \
  --output table
