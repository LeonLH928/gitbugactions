#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_COMMITS="${1:-100}"
N_EXECUTIONS="${2:-5}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

# 19 missing repos (ordered heaviest -> lightest) + mozilla-cargo-vet (already in silver/)
cat <<'EOF' > /tmp/missing_20_repos.json
[
  "silver/repos/kornelski-cargo-deb.json",
  "silver/repos/jstemmer-go-junit-report.json",
  "silver/repos/GoogleCloudPlatform-app-gradle-plugin.json",
  "silver/repos/DevinR528-cargo-sort.json",
  "silver/repos/volks73-cargo-wix.json",
  "silver/repos/KjellKod-g3log.json",
  "silver/repos/aleksandr-m-gitflow-maven-plugin.json",
  "silver/repos/LFDT-web3j-web3j-maven-plugin.json",
  "silver/repos/regexident-cargo-modules.json",
  "silver/repos/bytecodealliance-cargo-wasi.json",
  "silver/repos/aklajnert-pytest-subprocess.json",
  "silver/repos/hexops-autogold.json",
  "silver/repos/Kobzol-cargo-wizard.json",
  "silver/repos/fluentassertions-fluentassertions.analyzers.json",
  "silver/repos/flyingmutant-rapid.json",
  "silver/repos/foresterre-cargo-msrv.json",
  "silver/repos/gradle-gradle-build-scan-quickstart.json",
  "silver/repos/inguardians-peirates.json",
  "silver/repos/jonringer-nix-template.json",
  "silver/repos/mozilla-cargo-vet.json"
]
EOF

ARRAY_SIZE=$(jq 'length' /tmp/missing_20_repos.json)
aws s3 cp /tmp/missing_20_repos.json \
  "s3://${BUCKET}/manifests/missing_20_repos.json" --region "$REGION"

CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/missing_20_repos.json" /var/tmp/missing_20_repos.json
REPO_KEY=\$(python -c "import json; print(json.load(open('/var/tmp/missing_20_repos.json'))[\$IDX])")
REPO_FILE=\$(basename "\$REPO_KEY")
SAFE_SLUG="\${REPO_FILE%.json}"
WORK="/var/tmp/gba/mine_\${SAFE_SLUG}"

mkdir -p "\$WORK/repos" "\$WORK/out_bugs" "\$WORK/export" "\$WORK/filter" "\$WORK/final"
aws s3 cp "s3://${BUCKET}/\${REPO_KEY}" "\$WORK/repos/\${REPO_FILE}"

echo "=== Child \$IDX: \$SAFE_SLUG (Steps 2-5, On-Demand, Failures Only) ==="
python collect_bugs.py --data_path="\$WORK/repos" --results_path="\$WORK/out_bugs" \
  --n_workers=4 --collect_passing_commits=False --max_commits=${MAX_COMMITS}
python export_bugs.py --dataset_path="\$WORK/out_bugs" --output_folder_path="\$WORK/export"
python filter_bugs.py --bugs_path="\$WORK/out_bugs" --export_path="\$WORK/export" \
  --res_path="\$WORK/filter" --n_executions=${N_EXECUTIONS} --n_workers=4 --offline=False
python organize_bugs.py --collect_bugs_dir="\$WORK/out_bugs" --export_bugs_dir="\$WORK/export" \
  --filter_bugs_dir="\$WORK/filter" --output_dir="\$WORK/final"

aws s3 cp "\$WORK/out_bugs/" "s3://${BUCKET}/bronze/repo=\${SAFE_SLUG}/" --recursive --exclude "data.json"
aws s3 cp "\$WORK/final/bugs/" "s3://${BUCKET}/gold/repo=\${SAFE_SLUG}/" --recursive
rm -rf "\$WORK"
docker system prune -af --volumes || true
EOF
)

SFN_INPUT=$(jq -n --arg name "gba-mine-ondemand-20" --argjson size "$ARRAY_SIZE" --arg cmd "$CMD_SCRIPT" \
  '{job_name: $name, array_size: $size, command: ["bash", "-c", $cmd]}')

EXEC_ARN=$(aws stepfunctions start-execution \
  --region "$REGION" \
  --state-machine-arn "$SFN_ARN" \
  --input "$SFN_INPUT" \
  --query 'executionArn' --output text)

echo "✅ Phase B On-Demand rerun (Mining ${ARRAY_SIZE} repos, failures-only, max_commits=${MAX_COMMITS}, n_executions=${N_EXECUTIONS}) submitted."
echo "Execution ARN : $EXEC_ARN"
