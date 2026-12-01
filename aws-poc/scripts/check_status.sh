#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-ap-southeast-1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

echo "============================================================"
echo " 1. STEP FUNCTIONS EXECUTIONS (Latest 5)"
echo "============================================================"
aws stepfunctions list-executions \
  --region "$REGION" \
  --state-machine-arn "$SFN_ARN" \
  --max-results 5 \
  --query 'executions[].{Name:name,Status:status,Start:startDate,Stop:stopDate}' \
  --output table

echo ""
echo "============================================================"
echo " 2. AWS BATCH ARRAY JOBS (gba-poc-queue)"
echo "============================================================"
for JOB_NAME in gba-discover-100 gba-mine-100; do
  FOUND=0
  for STATUS in RUNNING RUNNABLE STARTING SUBMITTED PENDING SUCCEEDED FAILED; do
    JOB_ID=$(aws batch list-jobs \
      --region "$REGION" \
      --job-queue gba-poc-queue \
      --job-status "$STATUS" \
      --query "jobSummaryList[?jobName=='${JOB_NAME}']|[0].jobId" \
      --output text)

    if [[ -n "$JOB_ID" && "$JOB_ID" != "None" ]]; then
      FOUND=1
      aws batch describe-jobs \
        --region "$REGION" \
        --jobs "$JOB_ID" \
        --query 'jobs[0].{
          Phase:jobName,
          JobId:jobId,
          Overall:status,
          Total:arrayProperties.size,
          Runnable:arrayProperties.statusSummary.RUNNABLE,
          Starting:arrayProperties.statusSummary.STARTING,
          Running:arrayProperties.statusSummary.RUNNING,
          Succeeded:arrayProperties.statusSummary.SUCCEEDED,
          Failed:arrayProperties.statusSummary.FAILED
        }' \
        --output table
      break
    fi
  done
  if [[ "$FOUND" -eq 0 ]]; then
    echo "[$JOB_NAME] Not submitted yet."
  fi
done

echo ""
echo "============================================================"
echo " 3. COMPUTE CAPACITY & ACTIVE SPOT INSTANCES"
echo "============================================================"
aws batch describe-compute-environments \
  --region "$REGION" \
  --compute-environments gba-poc-spot-ce \
  --query 'computeEnvironments[0].{Status:status,State:state,Desired_vCPUs:computeResources.desiredvCpus,Max_vCPUs:computeResources.maxvCpus}' \
  --output table

aws ec2 describe-instances \
  --region "$REGION" \
  --filters "Name=instance-lifecycle,Values=spot" "Name=instance-state-name,Values=pending,running" \
  --query 'Reservations[].Instances[].{InstanceId:InstanceId,Type:InstanceType,State:State.Name,LaunchTime:LaunchTime}' \
  --output table

echo ""
echo "============================================================"
echo " 4. S3 DATA LAKE PROGRESS ($BUCKET)"
echo "============================================================"
SILVER_COUNT=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "silver/repos/" \
  --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo "0")
BRONZE_COUNT=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "bronze/" \
  --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo "0")
GOLD_MANIFESTS=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "gold/" \
  --query 'length(Contents[?ends_with(Key, `benchmark_manifest.json`)])' --output text 2>/dev/null || echo "0")

LOCAL_MERGED="NOT_CREATED"
[[ -f "$SCRIPT_DIR/benchmark_100_out/bugs/benchmark_manifest.json" ]] && LOCAL_MERGED="READY ($SCRIPT_DIR/benchmark_100_out/bugs/benchmark_manifest.json)"

printf "%-35s %s\n" "Phase A (silver/repos/*.json):" "$SILVER_COUNT verified repos"
printf "%-35s %s\n" "Phase B (bronze/*/*.json):" "$BRONZE_COUNT raw bug files"
printf "%-35s %s\n" "Phase B (gold/*/manifest.json):" "$GOLD_MANIFESTS completed repos"
printf "%-35s %s\n" "Phase C (local merged manifest):" "$LOCAL_MERGED"
