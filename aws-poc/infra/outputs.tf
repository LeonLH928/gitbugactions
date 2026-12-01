output "bucket_name" {
  value = aws_s3_bucket.data.bucket
}

output "ecr_repo_url" {
  value = aws_ecr_repository.gba.repository_url
}

output "job_queue_name" {
  value = aws_batch_job_queue.main.name
}

output "job_definition_name" {
  value = aws_batch_job_definition.worker.name
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.batch.name
}
