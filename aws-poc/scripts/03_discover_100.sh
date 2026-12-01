#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"
REGION="${AWS_REGION:-ap-southeast-1}"
MAX_REPOS_PER_LANG="${1:-13}"

BUCKET="$(terraform -chdir="$INFRA_DIR" output -raw bucket_name)"
SFN_ARN="$(terraform -chdir="$INFRA_DIR" output -raw state_machine_arn)"

cat <<'JSON' > /tmp/discovery_shards.json
[
  {"type": "lang", "name": "python",     "query": "pytest OR unittest language:python stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "java",       "query": "maven OR gradle language:java stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "javascript", "query": "jest OR mocha OR vitest language:javascript stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "typescript", "query": "vitest OR jest OR mocha language:typescript stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "go",         "query": "test language:go stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "rust",       "query": "cargo OR rust language:rust stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "csharp",     "query": "test OR xunit OR nunit language:csharp stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "lang", "name": "cpp",        "query": "unit test OR tests language:cpp stars:100..2000 pushed:>2024-01-01 size:<50000"},
  {"type": "sheet", "name": "sheet_repos", "queries": [
    "repo:Hieu200405/Website_MiniBlog",
    "repo:eatzyAdmin/eatzy_frontend",
    "repo:hieuduong1810/eatzy_microservices",
    "repo:LowTechTurtle/ServerlessURLShortener",
    "repo:devops-nhom6/Pawspa-DevOps",
    "repo:AnhGam/Document-Sharing",
    "repo:Ncyntrq/chat-server-microservices",
    "repo:quangtienngo661/luyen-thi-lai-xe-microservices",
    "repo:uit-facility-management/uit-fms-frontend",
    "repo:minh10m/SE359-Devops",
    "repo:Devops-eCommerce-Backend-2026/Devops-eCommerce-Backend",
    "repo:NguyenThanhTrung-N2T/VETFEED-MANAGEMENT",
    "repo:duongthuan0405/Chat_Microservices",
    "repo:23520904/aurews-seo",
    "repo:LeVanAnUITK19/XSMN",
    "repo:kelvin2250/SE359_DevOps",
    "repo:FossFalling/se359-devops-manager",
    "repo:thiengl2015/devops_UIT",
    "org:UIT-Buddy",
    "org:UIT-Travery",
    "org:egolia-uit"
  ]}
]
JSON
aws s3 cp /tmp/discovery_shards.json "s3://${BUCKET}/manifests/discovery_shards.json"

CMD_SCRIPT=$(cat <<EOF
set -euo pipefail
IDX="\${AWS_BATCH_JOB_ARRAY_INDEX:-0}"
aws s3 cp "s3://${BUCKET}/manifests/discovery_shards.json" /var/tmp/shards.json
WORK="/var/tmp/gba/discover_\${IDX}"
mkdir -p "\$WORK/repos"

SHARD_TYPE=\$(python -c "import json; print(json.load(open('/var/tmp/shards.json'))[\$IDX]['type'])")
if [[ "\$SHARD_TYPE" == "lang" ]]; then
  QUERY=\$(python -c "import json; print(json.load(open('/var/tmp/shards.json'))[\$IDX]['query'])")
  python collect_repos.py --query="\$QUERY" --out_path="\$WORK/repos" --max_repos=${MAX_REPOS_PER_LANG} --n_workers=4 --enable_cleanup=True --cleanup_interval=20
else
  python -c "import json; print('\n'.join(json.load(open('/var/tmp/shards.json'))[\$IDX]['queries']))" | while read -r Q; do
    python collect_repos.py --query="\$Q" --out_path="\$WORK/repos" --max_repos=5 --n_workers=2 --enable_cleanup=True || true
  done
fi

aws s3 cp "\$WORK/repos/" "s3://${BUCKET}/silver/repos/" --recursive
docker container prune -f || true
EOF
)

SFN_INPUT=$(jq -n --arg name "gba-discover-100" --argjson size 9 --arg cmd "$CMD_SCRIPT" \
  '{job_name: $name, array_size: $size, command: ["bash", "-c", $cmd]}')

EXEC_ARN=$(aws stepfunctions start-execution \
  --region "$REGION" \
  --state-machine-arn "$SFN_ARN" \
  --input "$SFN_INPUT" \
  --query 'executionArn' --output text)

echo "✅ Phase A (Discovery) submitted — safe to close terminal."
echo "Execution ARN : $EXEC_ARN"
echo "Console URL   : https://${REGION}.console.aws.amazon.com/states/home?region=${REGION}#/v2/executions/details/${EXEC_ARN}"
