#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_COMMITS="${1:-1000}"
N_EXECUTIONS="${2:-5}"
SINCE_DATE="${3:-2023-01-01 00:00 UTC}"
SPOT_QUEUE="${4:-gba-poc-spot-queue}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
JOB_DEF="$(terraform -chdir="$INFRA_DIR" output -raw job_definition_name)"

# -----------------------------------------------------------------------------
# 1. Diff silver/repos/ against gold/errors/ (excluding the 20 On-Demand repos)
# -----------------------------------------------------------------------------
aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "silver/repos/" \
  --query 'Contents[?ends_with(Key, `.json`)].Key' --output json > /tmp/all_silver.json

aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "gold/errors/" \
  --query 'Contents[?ends_with(Key, `benchmark_manifest.json`)].Key' --output json > /tmp/done_gold_errors.json

python3 - <<'PY'
import json, os

EXCLUDE = {
    "kornelski-cargo-deb",
    "jstemmer-go-junit-report",
    "GoogleCloudPlatform-app-gradle-plugin",
    "DevinR528-cargo-sort",
    "volks73-cargo-wix",
    "KjellKod-g3log",
    "aleksandr-m-gitflow-maven-plugin",
    "LFDT-web3j-web3j-maven-plugin",
    "regexident-cargo-modules",
    "bytecodealliance-cargo-wasi",
    "aklajnert-pytest-subprocess",
    "hexops-autogold",
    "Kobzol-cargo-wizard",
    "fluentassertions-fluentassertions.analyzers",
    "flyingmutant-rapid",
    "foresterre-cargo-msrv",
    "gradle-gradle-build-scan-quickstart",
    "inguardians-peirates",
    "jonringer-nix-template",
    "mozilla-cargo-vet",
}

silver = json.load(open("/tmp/all_silver.json")) or []
gold_errors = json.load(open("/tmp/done_gold_errors.json")) or []

done_slugs = set()
for k in gold_errors:
    # gold/errors/repo=<slug>/benchmark_manifest.json
    parts = k.split("/")
    if len(parts) >= 3 and parts[2].startswith("repo="):
        done_slugs.add(parts[2].replace("repo=", "", 1))

pending = []
for k in sorted(silver):
    slug = os.path.basename(k)[:-5]  # strip .json
    if slug not in EXCLUDE and slug not in done_slugs:
        pending.append(k)

with open("/tmp/deep_errors_66.json", "w") as f:
    json.dump(pending, f, indent=2)

print(f"Silver total: {len(silver)} | Excluded (On-Demand): {len(EXCLUDE)} | Done in gold/errors/: {len(done_slugs)} | Pending: {len(pending)}")
PY

ARRAY_SIZE=$(jq 'length' /tmp/deep_errors_66.json)
[[ "$ARRAY_SIZE" -gt 0 ]] || { echo "No pending repos to mine."; exit 0; }

aws s3 cp /tmp/deep_errors_66.json \
  "s3://${BUCKET}/manifests/deep_errors_66.json" --region "$REGION"

# -----------------------------------------------------------------------------
# 2. Build container command (Steps 2-5, Spot, Failures Only, 2023+ history)
# -----------------------------------------------------------------------------
CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/deep_errors_66.json" /var/tmp/deep_errors_66.json
REPO_KEY=\$(python -c "import json; print(json.load(open('/var/tmp/deep_errors_66.json'))[\$IDX])")
REPO_FILE=\$(basename "\$REPO_KEY")
SAFE_SLUG="\${REPO_FILE%.json}"
WORK="/var/tmp/gba/deep_\${SAFE_SLUG}"

mkdir -p "\$WORK/repos" "\$WORK/out_bugs" "\$WORK/export" "\$WORK/filter" "\$WORK/final"
aws s3 cp "s3://${BUCKET}/\${REPO_KEY}" "\$WORK/repos/\${REPO_FILE}"

echo "=== Child \$IDX: \$SAFE_SLUG (Steps 2-5, Spot, Failures Only, max_commits=${MAX_COMMITS}, since=${SINCE_DATE}) ==="
python collect_bugs.py --data_path="\$WORK/repos" --results_path="\$WORK/out_bugs" \
  --n_workers=4 --collect_passing_commits=False --max_commits=${MAX_COMMITS} \
  --filter_on_commit_time_start="${SINCE_DATE}"
python export_bugs.py --dataset_path="\$WORK/out_bugs" --output_folder_path="\$WORK/export"
python filter_bugs.py --bugs_path="\$WORK/out_bugs" --export_path="\$WORK/export" \
  --res_path="\$WORK/filter" --n_executions=${N_EXECUTIONS} --n_workers=4 --offline=False
python organize_bugs.py --collect_bugs_dir="\$WORK/out_bugs" --export_bugs_dir="\$WORK/export" \
  --filter_bugs_dir="\$WORK/filter" --output_dir="\$WORK/final"

aws s3 cp "\$WORK/out_bugs/" "s3://${BUCKET}/bronze/errors/repo=\${SAFE_SLUG}/" --recursive --exclude "data.json"
aws s3 cp "\$WORK/final/bugs/" "s3://${BUCKET}/gold/errors/repo=\${SAFE_SLUG}/" --recursive
rm -rf "\$WORK"
docker system prune -af --volumes || true
EOF
)

OVERRIDES=$(jq -n --arg cmd "$CMD_SCRIPT" '{command: ["bash", "-c", $cmd]}')

# -----------------------------------------------------------------------------
# 3. Submit to Spot Queue with retry_attempts=1
# -----------------------------------------------------------------------------
SUBMIT_ARGS=(
  --region "$REGION"
  --job-name "gba-deep-errors-66-spot"
  --job-queue "$SPOT_QUEUE"
  --job-definition "$JOB_DEF"
  --retry-strategy "attempts=1"
  --container-overrides "$OVERRIDES"
  --query 'jobId' --output text
)

if [[ "$ARRAY_SIZE" -gt 1 ]]; then
  SUBMIT_ARGS+=(--array-properties "size=${ARRAY_SIZE}")
fi

JOB_ID=$(aws batch submit-job "${SUBMIT_ARGS[@]}")

echo "✅ Deep error mining submitted to Spot queue ($SPOT_QUEUE)"
echo "Batch Job ID : $JOB_ID"
echo "Repos queued : $ARRAY_SIZE (max_commits=${MAX_COMMITS}, since='${SINCE_DATE}', n_executions=${N_EXECUTIONS}, retry_attempts=1)"
