#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_COMMITS="${1:-100}"
N_EXECUTIONS="${2:-5}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "silver/repos/" \
  --query 'Contents[?ends_with(Key, `.json`)].Key' --output json > /tmp/verified_repos.json

ARRAY_SIZE=$(jq 'length' /tmp/verified_repos.json)
echo "Found $ARRAY_SIZE verified repos in s3://${BUCKET}/silver/repos/"
[[ "$ARRAY_SIZE" -gt 0 ]] || { echo "No verified repos found. Wait for Phase A to finish."; exit 1; }

aws s3 cp /tmp/verified_repos.json "s3://${BUCKET}/manifests/verified_repos.json"

CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/verified_repos.json" /var/tmp/verified_repos.json
REPO_KEY=\$(python -c "import json; print(json.load(open('/var/tmp/verified_repos.json'))[\$IDX])")
REPO_FILE=\$(basename "\$REPO_KEY")
SAFE_SLUG="\${REPO_FILE%.json}"
WORK="/var/tmp/gba/mine_\${SAFE_SLUG}"

mkdir -p "\$WORK/repos" "\$WORK/out_bugs" "\$WORK/export" "\$WORK/filter" "\$WORK/final"
aws s3 cp "s3://${BUCKET}/\${REPO_KEY}" "\$WORK/repos/\${REPO_FILE}"

echo "=== Child \$IDX: \$SAFE_SLUG (Steps 2-5) ==="
python collect_bugs.py --data_path="\$WORK/repos" --results_path="\$WORK/out_bugs" \
  --n_workers=4 --collect_passing_commits=True --cap_normal_pass=False --max_commits=${MAX_COMMITS}
python export_bugs.py --dataset_path="\$WORK/out_bugs" --output_folder_path="\$WORK/export"
python filter_bugs.py --bugs_path="\$WORK/out_bugs" --export_path="\$WORK/export" \
  --res_path="\$WORK/filter" --n_executions=${N_EXECUTIONS} --n_workers=4 --offline=False
python organize_bugs.py --collect_bugs_dir="\$WORK/out_bugs" --export_bugs_dir="\$WORK/export" \
  --filter_bugs_dir="\$WORK/filter" --output_dir="\$WORK/final"

aws s3 cp "\$WORK/out_bugs/" "s3://${BUCKET}/bronze/repo=\${SAFE_SLUG}/" --recursive --exclude "data.json"
aws s3 cp "\$WORK/final/bugs/" "s3://${BUCKET}/gold/repo=\${SAFE_SLUG}/" --recursive
rm -rf "\$WORK"
docker container prune -f || true
EOF
)

SFN_INPUT=$(jq -n --arg name "gba-mine-100" --argjson size "$ARRAY_SIZE" --arg cmd "$CMD_SCRIPT" \
  '{job_name: $name, array_size: $size, command: ["bash", "-c", $cmd]}')

EXEC_ARN=$(aws stepfunctions start-execution \
  --region "$REGION" \
  --state-machine-arn "$SFN_ARN" \
  --input "$SFN_INPUT" \
  --query 'executionArn' --output text)

echo "✅ Phase B (Mining ${ARRAY_SIZE} repos, max_commits=${MAX_COMMITS}, n_executions=${N_EXECUTIONS}) submitted — safe to close terminal."
echo "Execution ARN : $EXEC_ARN"
echo "Console URL   : https://${REGION}.console.aws.amazon.com/states/home?region=${REGION}#/v2/executions/details/${EXEC_ARN}"
