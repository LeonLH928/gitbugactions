BUCKET="$(terraform -chdir=aws-poc/infra output -raw bucket_name)"
JOB_DEF="$(terraform -chdir=aws-poc/infra output -raw job_definition_name)"

CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
SAFE_SLUG="TheAlgorithms-Rust"
WORK="/var/tmp/gba/deep_\${SAFE_SLUG}"
mkdir -p "\$WORK/repos" "\$WORK/out_bugs" "\$WORK/export" "\$WORK/filter" "\$WORK/final"
aws s3 cp "s3://${BUCKET}/silver/repos/\${SAFE_SLUG}.json" "\$WORK/repos/\${SAFE_SLUG}.json"

python collect_bugs.py --data_path="\$WORK/repos" --results_path="\$WORK/out_bugs" \
  --n_workers=4 --collect_passing_commits=False --max_commits=1000 \
  --filter_on_commit_time_start="2023-01-01 00:00 UTC"
python export_bugs.py --dataset_path="\$WORK/out_bugs" --output_folder_path="\$WORK/export"
python filter_bugs.py --bugs_path="\$WORK/out_bugs" --export_path="\$WORK/export" \
  --res_path="\$WORK/filter" --n_executions=5 --n_workers=4 --offline=False
python organize_bugs.py --collect_bugs_dir="\$WORK/out_bugs" --export_bugs_dir="\$WORK/export" \
  --filter_bugs_dir="\$WORK/filter" --output_dir="\$WORK/final"

aws s3 cp "\$WORK/out_bugs/" "s3://${BUCKET}/bronze/errors/repo=\${SAFE_SLUG}/" --recursive --exclude "data.json"
aws s3 cp "\$WORK/final/bugs/" "s3://${BUCKET}/gold/errors/repo=\${SAFE_SLUG}/" --recursive
rm -rf "\$WORK"
docker system prune -af --volumes || true
EOF
)

aws batch submit-job \
  --region ap-southeast-1 \
  --job-name "gba-deep-errors-TheAlgorithms-Rust-od" \
  --job-queue "gba-poc-queue" \
  --job-definition "$JOB_DEF" \
  --retry-strategy "attempts=1" \
  --container-overrides "$(jq -n --arg cmd "$CMD_SCRIPT" '{command: ["bash", "-c", $cmd]}')" \
  --query 'jobId' --output text
