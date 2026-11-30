#!/usr/bin/env bash
set -euo pipefail

# Comprehensive 100-repo, 8-language GitBug-Actions benchmark collection runner
# Covers: Python, Java, JavaScript, TypeScript, Go, Rust, C#, C++
# Strategy: Collect all 6 taxonomy classes (TYPE_A..E + uncapped PASS) with raw Stage 1 incoming_diff

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

export PYTHONUNBUFFERED=1
export TMPDIR="${TMPDIR:-/var/tmp}"
export PATH="$HOME/.local/bin:$PATH"
if [[ -z "${GITHUB_ACCESS_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
    export GITHUB_ACCESS_TOKEN="$(gh auth token)"
fi

if [[ -f ".venv/bin/activate" ]]; then
    # shellcheck disable=SC1091
    source .venv/bin/activate
fi

SESSION_DIR="${SESSION_DIR:-$SCRIPT_DIR/data/experiments/benchmark_100}"
LOG_DIR="$SESSION_DIR/logs"
mkdir -p "$SESSION_DIR/repos" "$SESSION_DIR/out_bugs" "$SESSION_DIR/export" "$SESSION_DIR/filter" "$LOG_DIR"

N_WORKERS="${N_WORKERS:-4}"
MAX_REPOS_PER_LANG="${MAX_REPOS_PER_LANG:-20}"
MAX_COMMITS="${MAX_COMMITS:-100}"
N_EXECUTIONS="${N_EXECUTIONS:-5}"

QUERIES=(
    "pytest OR unittest language:python stars:100..2000 pushed:>2024-01-01 size:<50000"
    "maven OR gradle language:java stars:100..2000 pushed:>2024-01-01 size:<50000"
    "jest OR mocha OR vitest language:javascript stars:100..2000 pushed:>2024-01-01 size:<50000"
    "vitest OR jest OR mocha language:typescript stars:100..2000 pushed:>2024-01-01 size:<50000"
    "test language:go stars:100..2000 pushed:>2024-01-01 size:<50000"
    "cargo OR rust language:rust stars:100..2000 pushed:>2024-01-01 size:<50000"
    "test OR xunit OR nunit language:csharp stars:100..2000 pushed:>2024-01-01 size:<50000"
    "unit test OR tests language:cpp stars:100..2000 pushed:>2024-01-01 size:<50000"
)

echo "===================================================================="
echo " SafeCI / GitBug-Actions Comprehensive 100-Repo Benchmark Pipeline"
echo " Session dir : $SESSION_DIR"
echo " Workers     : $N_WORKERS | Max repos/lang: $MAX_REPOS_PER_LANG | Max commits/repo: $MAX_COMMITS"
echo " Executions  : $N_EXECUTIONS (Step 4) | cap_normal_pass=False"
echo "===================================================================="

# Step 1: Collect CI-capable repositories across 8 native languages
cleanup_act_volumes() {
    python -c "from gitbugactions.docker.client import prune_unused_act_volumes; n = prune_unused_act_volumes(min_age_seconds=0); print(f'[Cleanup] Pruned {n} unused act-* volumes') if n else None" || true
}
trap cleanup_act_volumes EXIT

for idx in "${!QUERIES[@]}"; do
    q="${QUERIES[$idx]}"
    lang_tag="$(echo "$q" | grep -oE 'language:[^ ]+' | cut -d: -f2)"
    existing_count="$(python - "$SESSION_DIR/repos" "$lang_tag" <<'PY'
import glob, json, sys
repos_dir, tag = sys.argv[1], sys.argv[2].lower()
aliases = {"csharp": "c#", "cpp": "c++"}
target = aliases.get(tag, tag)
count = 0
for p in glob.glob(f"{repos_dir}/*.json"):
    try:
        d = json.load(open(p))
    except Exception:
        continue
    lang = (d.get("language") or "").lower()
    tests = (d.get("actions_run") or {}).get("tests") or []
    if lang == target and d.get("actions_successful") and len(tests) > 0:
        count += 1
print(count)
PY
)"
    if (( existing_count >= MAX_REPOS_PER_LANG )); then
        echo "[Step 1 ($((idx + 1))/${#QUERIES[@]})] Skipping $lang_tag (already have $existing_count/$MAX_REPOS_PER_LANG verified repos)"
        continue
    fi
    echo "[Step 1 ($((idx + 1))/${#QUERIES[@]})] Collecting repos for $lang_tag ..."
    python collect_repos.py \
        --query="$q" \
        --out_path="$SESSION_DIR/repos" \
        --n_workers="$N_WORKERS" \
        --max_repos="$MAX_REPOS_PER_LANG" \
        --use_template_workflows=False \
        --enable_cleanup=True \
        --cleanup_interval=40 \
        2>&1 | tee "$LOG_DIR/step1_${lang_tag}.log"
done
cleanup_act_volumes

# Step 2: Collect candidate bug & PASS commits + raw Stage 1 incoming_diff
echo "[Step 2] Collecting commits (max_commits=$MAX_COMMITS, cap_normal_pass=False) ..."
python collect_bugs.py \
    --data_path="$SESSION_DIR/repos" \
    --results_path="$SESSION_DIR/out_bugs" \
    --n_workers="$N_WORKERS" \
    --collect_passing_commits=True \
    --cap_normal_pass=False \
    --max_commits="$MAX_COMMITS" \
    --strategies='("PIPELINE_CONFIG","DEPENDENCY_CONFLICT","INFRA_FAILURE","FAIL_PASS","PRE_EXISTING","FLAKY_CANDIDATE","NORMAL_PASS")' \
    2>&1 | tee "$LOG_DIR/step2_collect_bugs.log"
cleanup_act_volumes

# Step 3: Export reproducible Docker test environments
echo "[Step 3] Exporting Docker environments ..."
python export_bugs.py \
    --dataset_path="$SESSION_DIR/out_bugs" \
    --output_folder_path="$SESSION_DIR/export" \
    2>&1 | tee "$LOG_DIR/step3_export_bugs.log"
cleanup_act_volumes

# Step 4: Filter / verify commits inside containers (flaky vs non-flaky vs fail)
echo "[Step 4] Filtering bugs (n_executions=$N_EXECUTIONS) ..."
python filter_bugs.py \
    --bugs_path="$SESSION_DIR/out_bugs" \
    --export_path="$SESSION_DIR/export" \
    --res_path="$SESSION_DIR/filter" \
    --n_executions="$N_EXECUTIONS" \
    --n_workers="$N_WORKERS" \
    --offline=False \
    2>&1 | tee "$LOG_DIR/step4_filter_bugs.log"
cleanup_act_volumes

# Step 5: Organize final taxonomy (TYPE_A..E + PASS) & manifest
echo "[Step 5] Organizing final taxonomy and manifest ..."
python organize_bugs.py \
    --collect_bugs_dir="$SESSION_DIR/out_bugs" \
    --export_bugs_dir="$SESSION_DIR/export" \
    --filter_bugs_dir="$SESSION_DIR/filter" \
    --output_dir="$SESSION_DIR" \
    2>&1 | tee "$LOG_DIR/step5_organize_bugs.log"

echo "Done! Final manifest: $SESSION_DIR/bugs/benchmark_manifest.json"
