#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-ap-southeast-1}"
END_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
START_TIME=$(date -u -d "30 minutes ago" +"%Y-%m-%dT%H:%M:%SZ")

INSTANCES=$(aws ec2 describe-instances \
  --region "$REGION" \
  --filters "Name=instance-lifecycle,Values=spot" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType]' \
  --output text)

if [[ -z "$INSTANCES" ]]; then
  echo "No running Spot instances found in $REGION."
  exit 0
fi

printf "%-20s %-14s %-12s %-12s %s\n" "INSTANCE_ID" "TYPE" "LATEST_AVG%" "PEAK_MAX%" "LAST_TIMESTAMP"
printf "%-20s %-14s %-12s %-12s %s\n" "--------------------" "--------------" "------------" "------------" "--------------------"

while read -r ID TYPE; do
  STATS=$(aws cloudwatch get-metric-statistics \
    --region "$REGION" \
    --namespace AWS/EC2 \
    --metric-name CPUUtilization \
    --dimensions Name=InstanceId,Value="$ID" \
    --start-time "$START_TIME" \
    --end-time "$END_TIME" \
    --period 300 \
    --statistics Average Maximum \
    --query 'sort_by(Datapoints, &Timestamp)[-1].[Average,Maximum,Timestamp]' \
    --output text)

  if [[ -z "$STATS" || "$STATS" == "None" ]]; then
    printf "%-20s %-14s %-12s %-12s %s\n" "$ID" "$TYPE" "N/A" "N/A" "warming up"
  else
    read -r AVG MAX TS <<< "$STATS"
    printf "%-20s %-14s %-12.1f %-12.1f %s\n" "$ID" "$TYPE" "$AVG" "$MAX" "$TS"
  fi
done <<< "$INSTANCES"
