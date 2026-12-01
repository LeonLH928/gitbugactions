#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

REGION="${AWS_REGION:-ap-southeast-1}"
ECR_URL="$(terraform -chdir="$INFRA_DIR" output -raw ecr_repo_url)"
REGISTRY="${ECR_URL%%/*}"

echo "Logging in to ECR ($REGISTRY)..."
aws ecr get-login-password --region "$REGION" | podman login --username AWS --password-stdin "$REGISTRY"

echo "Tagging and pushing gba-worker:latest -> $ECR_URL:latest ..."
podman tag gba-worker:latest "$ECR_URL:latest"
podman push "$ECR_URL:latest"

echo "Verifying image in ECR..."
aws ecr list-images --repository-name gitbugactions --region "$REGION"
