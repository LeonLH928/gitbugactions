#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_REPOS_PER_LANG="${1:-10}"
SPOT_QUEUE="${2:-gba-poc-spot-queue}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
JOB_DEF="$(terraform -chdir="$INFRA_DIR" output -raw job_definition_name)"

# -----------------------------------------------------------------------------
# 1. Seed the 5 known real-world repos directly into s3://${BUCKET}/silver/repos/
# -----------------------------------------------------------------------------
STUB_DIR="/tmp/realworld_stubs"
rm -rf "$STUB_DIR" && mkdir -p "$STUB_DIR"

python3 - "$STUB_DIR" <<'PY'
import json, os, sys

out_dir = sys.argv[1]
repos = [
    ("pytest-dev/pytest-rerunfailures", "python"),
    ("jest-community/jest-junit", "javascript"),
    ("firsttris/vscode-jest-runner", "typescript"),
    ("gitbugactions/markedj", "java"),
    ("gitbugactions/EvalEx", "java"),
]

for full_name, lang in repos:
    slug = full_name.replace("/", "-")
    stub = {
        "repository": full_name,
        "language": lang,
        "number_of_test_actions": 1,
        "actions_successful": True,
        "actions_run": {"tests": [{}]},
    }
    with open(os.path.join(out_dir, f"{slug}.json"), "w") as f:
        json.dump(stub, f, indent=2)
PY

aws s3 cp "$STUB_DIR/" "s3://${BUCKET}/silver/repos/" --recursive --region "$REGION"
echo "✅ Seeded 5 real-world repo stubs into s3://${BUCKET}/silver/repos/"

# -----------------------------------------------------------------------------
# 2. Upload Wave 2 discovery shards (8 languages, stars:2001..1000000)
# -----------------------------------------------------------------------------
cat <<'JSON' > /tmp/discovery_shards_wave2.json
[
  {"name": "python",     "query": "pytest OR unittest language:python stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "java",       "query": "maven OR gradle language:java stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "javascript", "query": "jest OR mocha OR vitest language:javascript stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "typescript", "query": "vitest OR jest OR mocha language:typescript stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "go",         "query": "test language:go stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "rust",       "query": "cargo OR rust language:rust stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "csharp",     "query": "test OR xunit OR nunit language:csharp stars:2001..1000000 pushed:>2024-01-01 size:<50000"},
  {"name": "cpp",        "query": "unit test OR tests language:cpp stars:2001..1000000 pushed:>2024-01-01 size:<50000"}
]
JSON

aws s3 cp /tmp/discovery_shards_wave2.json \
  "s3://${BUCKET}/manifests/discovery_shards_wave2.json" --region "$REGION"

# -----------------------------------------------------------------------------
# 3. Submit 8-child Batch Array Job directly to Spot queue
# -----------------------------------------------------------------------------
CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/discovery_shards_wave2.json" /var/tmp/shards_w2.json
WORK="/var/tmp/gba/discover_w2_\${IDX}"
mkdir -p "\$WORK/repos"

LANG_NAME=\$(python -c "import json; print(json.load(open('/var/tmp/shards_w2.json'))[\$IDX]['name'])")
QUERY=\$(python -c "import json; print(json.load(open('/var/tmp/shards_w2.json'))[\$IDX]['query'])")

echo "=== Wave 2 Discovery Child \$IDX (\$LANG_NAME) ==="
python collect_repos.py \
  --query="\$QUERY" \
  --out_path="\$WORK/repos" \
  --max_repos=${MAX_REPOS_PER_LANG} \
  --n_workers=4 \
  --enable_cleanup=True \
  --cleanup_interval=20

aws s3 cp "\$WORK/repos/" "s3://${BUCKET}/silver/repos/" --recursive
rm -rf "\$WORK"
docker system prune -af --volumes || true
EOF
)

OVERRIDES=$(jq -n --arg cmd "$CMD_SCRIPT" '{command: ["bash", "-c", $cmd]}')

JOB_ID=$(aws batch submit-job \
  --region "$REGION" \
  --job-name "gba-discover-wave2-spot" \
  --job-queue "$SPOT_QUEUE" \
  --job-definition "$JOB_DEF" \
  --array-properties size=8 \
  --container-overrides "$OVERRIDES" \
  --query 'jobId' --output text)

echo "✅ Wave 2 Phase A submitted to Spot queue ($SPOT_QUEUE) — safe to close terminal."
echo "Batch Array Job ID : $JOB_ID"
echo "Max repos / lang   : $MAX_REPOS_PER_LANG"
