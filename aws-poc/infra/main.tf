terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

resource "random_id" "suffix" {
  byte_length = 4
}

# -----------------------------------------------------------------------------
# 1. Networking (Public Subnets + IGW + S3 Gateway Endpoint, No NAT)
# -----------------------------------------------------------------------------
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "${var.project_name}-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.project_name}-igw" }
}

locals {
  azs = ["${var.aws_region}a", "${var.aws_region}b", "${var.aws_region}c"]
}

resource "aws_subnet" "public" {
  count                   = length(local.azs)
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-public-${local.azs[count.index]}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "${var.project_name}-public-rt" }
}

resource "aws_route_table_association" "public" {
  count          = length(aws_subnet.public)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id]
  tags              = { Name = "${var.project_name}-s3-endpoint" }
}

resource "aws_security_group" "batch_outbound_only" {
  name        = "${var.project_name}-batch-sg"
  description = "Outbound-only SG for AWS Batch workers"
  vpc_id      = aws_vpc.main.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# -----------------------------------------------------------------------------
# 2. S3 Bucket, ECR Repository, SSM Secret, CloudWatch Logs
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "data" {
  bucket        = "${var.project_name}-data-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "data" {
  bucket                  = aws_s3_bucket.data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "data" {
  bucket = aws_s3_bucket.data.id

  rule {
    id     = "expire-bronze-and-multipart"
    status = "Enabled"
    filter { prefix = "bronze/" }
    expiration { days = 30 }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}

resource "aws_ecr_repository" "gba" {
  name         = "gitbugactions"
  force_delete = true
}

resource "aws_ecr_lifecycle_policy" "gba" {
  repository = aws_ecr_repository.gba.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep only 1 image"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 1
      }
      action = { type = "expire" }
    }]
  })
}

resource "aws_ssm_parameter" "github_token" {
  name  = "/${var.project_name}/github_token"
  type  = "SecureString"
  value = var.github_token
}

resource "aws_cloudwatch_log_group" "batch" {
  name              = "/aws/batch/${var.project_name}"
  retention_in_days = 7
}

# -----------------------------------------------------------------------------
# 3. IAM Roles (ECS Instance Role, Batch Execution Role, Batch Job Role)
# -----------------------------------------------------------------------------
resource "aws_iam_role" "ecs_instance" {
  name = "${var.project_name}-ecs-instance-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_instance" {
  role       = aws_iam_role.ecs_instance.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_instance_profile" "ecs_instance" {
  name = "${var.project_name}-ecs-instance-profile"
  role = aws_iam_role.ecs_instance.name
}

resource "aws_iam_role" "batch_execution" {
  name = "${var.project_name}-batch-exec-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "batch_execution_ecs" {
  role       = aws_iam_role.batch_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "batch_execution_ssm" {
  name = "read-github-token"
  role = aws_iam_role.batch_execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["ssm:GetParameters", "ssm:GetParameter"]
      Resource = [aws_ssm_parameter.github_token.arn]
    }]
  })
}

resource "aws_iam_role" "batch_job" {
  name = "${var.project_name}-batch-job-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "batch_job_s3" {
  name = "gba-poc-batch-job-s3"
  role = aws_iam_role.batch_job.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = [
          "${aws_s3_bucket.data.arn}/bronze/*",
          "${aws_s3_bucket.data.arn}/silver/*",
          "${aws_s3_bucket.data.arn}/gold/*",
          "${aws_s3_bucket.data.arn}/manifests/*"
        ]
      }
    ]
  })
}

# -----------------------------------------------------------------------------
# 4. EC2 Launch Template (150 GB gp3 EBS + /var/tmp/gba)
# -----------------------------------------------------------------------------
resource "aws_launch_template" "batch_ec2" {
  name_prefix = "${var.project_name}-lt-"

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 200
      volume_type           = "gp3"
      iops                  = 3000
      throughput            = 250
      delete_on_termination = true
    }
  }

  user_data = base64encode(<<-EOF
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="==BOUNDARY=="

--==BOUNDARY==
Content-Type: text/x-shellscript; charset="us-ascii"

#!/bin/bash
mkdir -p /var/tmp/gba && chmod 777 /var/tmp/gba
--==BOUNDARY==--
EOF
  )
}

# -----------------------------------------------------------------------------
# 5. AWS Batch (EC2 On-Demand Compute Environment, Queue, Job Definition)
# -----------------------------------------------------------------------------
resource "aws_batch_compute_environment" "ondemand" {
  compute_environment_name = "${var.project_name}-ondemand-ce"
  type                     = "MANAGED"

  compute_resources {
    type                = "EC2"
    allocation_strategy = "BEST_FIT_PROGRESSIVE"
    min_vcpus           = 0
    max_vcpus           = 64
    instance_type       = ["r6i.2xlarge", "r6a.2xlarge", "r5.2xlarge"]
    instance_role       = aws_iam_instance_profile.ecs_instance.arn
    subnets             = aws_subnet.public[*].id
    security_group_ids  = [aws_security_group.batch_outbound_only.id]

    ec2_configuration {
      image_type = "ECS_AL2023"
    }

    launch_template {
      launch_template_id = aws_launch_template.batch_ec2.id
      version            = "$Latest"
    }
  }
}

resource "aws_batch_job_queue" "main" {
  name     = "${var.project_name}-queue"
  state    = "ENABLED"
  priority = 1

  compute_environment_order {
    order               = 1
    compute_environment = aws_batch_compute_environment.ondemand.arn
  }
}

resource "aws_batch_job_definition" "worker" {
  name                  = "${var.project_name}-worker"
  type                  = "container"
  platform_capabilities = ["EC2"]

  retry_strategy {
    attempts = 1
  }

  timeout {
    attempt_duration_seconds = 86400
  }

  container_properties = jsonencode({
    image            = "${aws_ecr_repository.gba.repository_url}:latest"
    executionRoleArn = aws_iam_role.batch_execution.arn
    jobRoleArn       = aws_iam_role.batch_job.arn
    privileged       = true
    resourceRequirements = [
      { type = "VCPU", value = "8" },
      { type = "MEMORY", value = "56000" }
    ]
    environment = [
      { name = "TMPDIR", value = "/var/tmp" },
      { name = "ACT_CACHE_BASE", value = "/var/tmp/act-cache" },
      { name = "N_WORKERS", value = "2" },
      { name = "MAX_COMMITS", value = "3" },
      { name = "S3_BRONZE_URI", value = "s3://${aws_s3_bucket.data.bucket}/bronze" }
    ]
    secrets = [
      { name = "GITHUB_ACCESS_TOKEN", valueFrom = aws_ssm_parameter.github_token.arn }
    ]
    volumes = [
      { name = "docker-sock", host = { sourcePath = "/var/run/docker.sock" } },
      { name = "var-tmp", host = { sourcePath = "/var/tmp" } }
    ]
    mountPoints = [
      { sourceVolume = "docker-sock", containerPath = "/var/run/docker.sock", readOnly = false },
      { sourceVolume = "var-tmp", containerPath = "/var/tmp", readOnly = false }
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.batch.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "gate1"
      }
    }
  })
}

resource "aws_batch_compute_environment" "spot_discovery" {
  compute_environment_name = "${var.project_name}-spot-ce"
  type                     = "MANAGED"

  compute_resources {
    type                = "SPOT"
    allocation_strategy = "SPOT_CAPACITY_OPTIMIZED"
    min_vcpus           = 0
    max_vcpus           = 256
    instance_type       = ["r6i.2xlarge", "r6a.2xlarge", "r5.2xlarge"]
    instance_role       = aws_iam_instance_profile.ecs_instance.arn
    subnets             = aws_subnet.public[*].id
    security_group_ids  = [aws_security_group.batch_outbound_only.id]

    ec2_configuration {
      image_type = "ECS_AL2023"
    }

    launch_template {
      launch_template_id = aws_launch_template.batch_ec2.id
      version            = "$Latest"
    }
  }
}

resource "aws_batch_job_queue" "spot" {
  name     = "${var.project_name}-spot-queue"
  state    = "ENABLED"
  priority = 1

  compute_environment_order {
    order               = 1
    compute_environment = aws_batch_compute_environment.spot_discovery.arn
  }
}
