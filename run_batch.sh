#!/usr/bin/env bash
# Usage: ./run_batch.sh <batch_name> "<github repo query>" [max_commits=30]
# Runs steps 1-5 into data/experiments/until5/<batch_name>/ (new repos only per batch).
set -e
B="data/experiments/until5/$1"; Q="$2"; MC="${3:-30}"
export PYTHONUNBUFFERED=1 PATH="$HOME/.local/bin:$PATH" GITHUB_ACCESS_TOKEN="$(gh auth token)"
source .venv/bin/activate
mkdir -p "$B"
[ -d "$B/repos" ] && [ -n "$(ls -A "$B/repos" 2>/dev/null)" ] || python collect_repos.py --query="$Q" --out_path="$B/repos" --n_workers=1
python collect_bugs.py --data_path="$B/repos" --results_path="$B/out_bugs" --n_workers=1 \
  --collect_passing_commits=True --max_commits="$MC" \
  --strategies='("PIPELINE_CONFIG","DEPENDENCY_CONFLICT","INFRA_FAILURE","FAIL_PASS","PRE_EXISTING","FLAKY_CANDIDATE","NORMAL_PASS")'
python export_bugs.py --dataset_path="$B/out_bugs" --output_folder_path="$B/export"
python filter_bugs.py --bugs_path="$B/out_bugs" --export_path="$B/export" --res_path="$B/filter" --n_executions=2 --offline=False
python organize_bugs.py --collect_bugs_dir="$B/out_bugs" --export_bugs_dir="$B/export" --filter_bugs_dir="$B/filter" --output_dir="$B"
python aggregate_until5.py
