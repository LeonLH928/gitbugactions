locals {
  batch_ecs_cluster_name = element(split("/", aws_batch_compute_environment.ondemand.ecs_cluster_arn), 1)
}

# 1. Alert if On-Demand fleet CPU is over-saturated (>95% for 10 min)
resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "${var.project_name}-cpu-high"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "CPUUtilization"
  namespace           = "AWS/ECS"
  period              = 300
  statistic           = "Average"
  threshold           = 95
  treat_missing_data  = "notBreaching"
  alarm_description   = "Batch On-Demand fleet CPU > 95% for 10m (risk of act timeouts)"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    ClusterName = local.batch_ecs_cluster_name
  }
}

# 2. Alert if On-Demand fleet CPU is under-utilized (<25% for 15 min while running)
resource "aws_cloudwatch_metric_alarm" "cpu_low" {
  alarm_name          = "${var.project_name}-cpu-low"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 3
  metric_name         = "CPUUtilization"
  namespace           = "AWS/ECS"
  period              = 300
  statistic           = "Average"
  threshold           = 25
  treat_missing_data  = "notBreaching" # Stays OK when scaled to 0
  alarm_description   = "Batch On-Demand fleet CPU < 25% for 15m (under-utilized)"
  alarm_actions       = [aws_sns_topic.alerts.arn]

  dimensions = {
    ClusterName = local.batch_ecs_cluster_name
  }
}

# 3. Alert on OOM kills (exitcode 137) or EBS disk full in container logs
resource "aws_cloudwatch_log_metric_filter" "oom_or_disk_full" {
  name           = "${var.project_name}-oom-or-disk-full"
  log_group_name = aws_cloudwatch_log_group.batch.name
  pattern        = "?\"exitcode '137'\" ?\"OOMKilled\" ?\"No space left on device\""

  metric_transformation {
    name          = "OomOrDiskFullCount"
    namespace     = "GBA/Batch"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_metric_alarm" "oom_or_disk_full" {
  alarm_name          = "${var.project_name}-oom-or-disk-full"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "OomOrDiskFullCount"
  namespace           = "GBA/Batch"
  period              = 300
  statistic           = "Sum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "Detected OOM kill (137) or EBS disk full in Batch logs"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}
