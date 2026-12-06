# Monitoring layer (owner: Haitham Mohamed): one alert topic, a small set of
# meaningful CloudWatch alarms, two EventBridge detection rules, and a free
# CloudWatch dashboard.
#
# This file consumes the other layers; it does not modify them.
#
# Reused from network.tf:
#   local.name_prefix, data.aws_region.current
# Reused from compute.tf:
#   aws_lb.app, aws_lb_target_group.app, aws_autoscaling_group.app
# Reused from data.tf:
#   aws_db_instance.main
#
# Cost position: CloudWatch alarms cost 0.10 USD per alarm-month after the first
# 10, the dashboard is free (first 3), SNS email notifications are free within
# the monthly allowance, and EventBridge rules on AWS service events are free.
# Nothing here enables detailed monitoring, Performance Insights, Enhanced
# Monitoring, or log ingestion.

# --- Monitoring inputs --------------------------------------------------------
# Kept here, as compute.tf and data.tf do, so this branch changes only its own
# files. Move these into variables.tf at integration time if the team prefers.

variable "alarm_email" {
  description = "Optional email address subscribed to the alert topic. Null or empty creates no subscription, so the alarms stay silent in the console."
  type        = string
  default     = null

  validation {
    condition     = var.alarm_email == null || var.alarm_email == "" || can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alarm_email))
    error_message = "alarm_email must be null, empty, or a single valid email address."
  }
}

variable "enable_alarms" {
  description = "Create the five CloudWatch alarms. Each alarm costs 0.10 USD per month beyond the 10 free alarms per account."
  type        = bool
  default     = true
}

variable "enable_detection_rules" {
  description = "Create the EventBridge rules for root account usage and CloudTrail configuration changes. Free for AWS service events; they only need the SNS topic."
  type        = bool
  default     = true
}

variable "enable_dashboard" {
  description = "Create the CloudWatch dashboard. The first three dashboards per account are free."
  type        = bool
  default     = true
}

variable "asg_cpu_alarm_threshold" {
  description = "Average EC2 CPU percentage across the Auto Scaling Group that triggers the scaling-health alarm."
  type        = number
  default     = 80

  validation {
    condition     = var.asg_cpu_alarm_threshold > 0 && var.asg_cpu_alarm_threshold <= 100
    error_message = "asg_cpu_alarm_threshold must be between 1 and 100."
  }
}

variable "rds_cpu_alarm_threshold" {
  description = "Average RDS CPU percentage that triggers the database alarm."
  type        = number
  default     = 80

  validation {
    condition     = var.rds_cpu_alarm_threshold > 0 && var.rds_cpu_alarm_threshold <= 100
    error_message = "rds_cpu_alarm_threshold must be between 1 and 100."
  }
}

variable "rds_free_storage_alarm_bytes" {
  description = "Free storage in bytes below which the RDS alarm fires. The default is 2 GiB."
  type        = number
  default     = 2147483648
}

# --- Alert topic --------------------------------------------------------------
# One topic for every alarm and detection rule. Email is the only subscriber
# because it is free and enough for the demo; chat or ticketing integrations are
# out of scope.

resource "aws_sns_topic" "alerts" {
  name = "${local.name_prefix}-alerts"

  tags = {
    Name = "${local.name_prefix}-alerts"
  }
}

resource "aws_sns_topic_subscription" "email" {
  count = var.alarm_email == null || var.alarm_email == "" ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# Default topic policy, plus the two service principals that need to publish:
# CloudWatch alarms and EventBridge rules. Same-account only.
data "aws_iam_policy_document" "alerts" {
  statement {
    sid    = "AccountOwner"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = [
      "sns:GetTopicAttributes",
      "sns:SetTopicAttributes",
      "sns:AddPermission",
      "sns:RemovePermission",
      "sns:DeleteTopic",
      "sns:Subscribe",
      "sns:ListSubscriptionsByTopic",
      "sns:Publish"
    ]
    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    sid    = "CloudWatchAlarms"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid    = "EventBridgeRules"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}

# --- CloudWatch alarms --------------------------------------------------------
# Five alarms only, each tied to a failure mode the demo can explain:
#   1. ALB has an unhealthy target (the app is not reachable).
#   2. The target group is returning 5xx errors.
#   3. The app instances are CPU-saturated.
#   4. The database is CPU-saturated.
#   5. The database is running out of storage.
# Detailed monitoring is off (the ASG does not enable it), so these use the
# standard 5-minute metrics except the ALB target health alarm, which is 1-minute.

resource "aws_cloudwatch_metric_alarm" "alb_unhealthy_hosts" {
  count = var.enable_alarms ? 1 : 0

  alarm_name          = "${local.name_prefix}-alb-unhealthy-hosts"
  alarm_description   = "At least one ALB target is unhealthy for 2 minutes. Check the target group health and the app on port ${local.app_port}."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 2
  threshold           = 1
  metric_name         = "UnhealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  treat_missing_data  = "notBreaching"

  dimensions = {
    LoadBalancer = aws_lb.app.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${local.name_prefix}-alb-unhealthy-hosts"
  }
}

resource "aws_cloudwatch_metric_alarm" "alb_target_5xx" {
  count = var.enable_alarms ? 1 : 0

  alarm_name          = "${local.name_prefix}-alb-target-5xx"
  alarm_description   = "The target group returned 5 or more 5xx responses in 5 minutes."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  threshold           = 5
  metric_name         = "HTTPCode_Target_5XX_Count"
  namespace           = "AWS/ApplicationELB"
  period              = 300
  statistic           = "Sum"
  treat_missing_data  = "notBreaching"

  dimensions = {
    LoadBalancer = aws_lb.app.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${local.name_prefix}-alb-target-5xx"
  }
}

resource "aws_cloudwatch_metric_alarm" "asg_cpu" {
  count = var.enable_alarms ? 1 : 0

  alarm_name          = "${local.name_prefix}-app-cpu-high"
  alarm_description   = "Average CPU across the app Auto Scaling Group is above ${var.asg_cpu_alarm_threshold}% for 10 minutes."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = var.asg_cpu_alarm_threshold
  metric_name         = "CPUUtilization"
  namespace           = "AWS/EC2"
  period              = 300
  statistic           = "Average"
  treat_missing_data  = "notBreaching"

  dimensions = {
    AutoScalingGroupName = aws_autoscaling_group.app.name
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${local.name_prefix}-app-cpu-high"
  }
}

resource "aws_cloudwatch_metric_alarm" "rds_cpu" {
  count = var.enable_alarms ? 1 : 0

  alarm_name          = "${local.name_prefix}-db-cpu-high"
  alarm_description   = "Average database CPU is above ${var.rds_cpu_alarm_threshold}% for 10 minutes."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = var.rds_cpu_alarm_threshold
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.main.identifier
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${local.name_prefix}-db-cpu-high"
  }
}

resource "aws_cloudwatch_metric_alarm" "rds_free_storage" {
  count = var.enable_alarms ? 1 : 0

  alarm_name          = "${local.name_prefix}-db-storage-low"
  alarm_description   = "Free database storage is below ${var.rds_free_storage_alarm_bytes} bytes (2 GiB by default)."
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 1
  threshold           = var.rds_free_storage_alarm_bytes
  metric_name         = "FreeStorageSpace"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Minimum"
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBInstanceIdentifier = aws_db_instance.main.identifier
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]

  tags = {
    Name = "${local.name_prefix}-db-storage-low"
  }
}

# --- EventBridge detection rules ---------------------------------------------
# Two high-signal, zero-cost rules on the default event bus. They cover the
# "security finding -> alert" part of the incident-response story without
# paying for log ingestion.

# Root account usage: any sign-in as the root user should be reviewed.
resource "aws_cloudwatch_event_rule" "root_usage" {
  count = var.enable_detection_rules ? 1 : 0

  name        = "${local.name_prefix}-root-account-usage"
  description = "Alerts when the AWS account root user signs in."

  event_pattern = jsonencode({
    source      = ["aws.signin"]
    detail-type = ["AWS Console Sign In via CloudTrail"]
    detail = {
      userIdentity = {
        type = ["Root"]
      }
    }
  })

  tags = {
    Name = "${local.name_prefix}-root-account-usage"
  }
}

resource "aws_cloudwatch_event_target" "root_usage" {
  count = var.enable_detection_rules ? 1 : 0

  rule = aws_cloudwatch_event_rule.root_usage[0].name
  arn  = aws_sns_topic.alerts.arn
}

# Audit tampering: stopping, deleting or reconfiguring the trail is an
# incident, not a routine change.
resource "aws_cloudwatch_event_rule" "cloudtrail_changes" {
  count = var.enable_detection_rules ? 1 : 0

  name        = "${local.name_prefix}-cloudtrail-config-change"
  description = "Alerts when the CloudTrail trail is stopped, deleted or reconfigured."

  event_pattern = jsonencode({
    source      = ["aws.cloudtrail"]
    detail-type = ["AWS API Call via CloudTrail"]
    detail = {
      eventName = ["StopLogging", "DeleteTrail", "UpdateTrail", "PutEventSelectors"]
    }
  })

  tags = {
    Name = "${local.name_prefix}-cloudtrail-config-change"
  }
}

resource "aws_cloudwatch_event_target" "cloudtrail_changes" {
  count = var.enable_detection_rules ? 1 : 0

  rule = aws_cloudwatch_event_rule.cloudtrail_changes[0].name
  arn  = aws_sns_topic.alerts.arn
}

# --- Dashboard ----------------------------------------------------------------
# Four widgets: ALB traffic and errors, ALB target latency, app CPU, database
# health. Free, and it makes the final walkthrough readable in one screen.

locals {
  dashboard_widgets = [
    {
      type   = "metric"
      x      = 0
      y      = 0
      width  = 12
      height = 6
      properties = {
        title  = "ALB requests and target 5xx"
        region = data.aws_region.current.region
        view   = "timeSeries"
        stat   = "Sum"
        period = 300
        metrics = [
          ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", aws_lb.app.arn_suffix],
          ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", aws_lb.app.arn_suffix],
        ]
      }
    },
    {
      type   = "metric"
      x      = 12
      y      = 0
      width  = 12
      height = 6
      properties = {
        title  = "ALB target response time and unhealthy hosts"
        region = data.aws_region.current.region
        view   = "timeSeries"
        period = 300
        metrics = [
          ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", aws_lb.app.arn_suffix, { stat = "Average" }],
          ["AWS/ApplicationELB", "UnhealthyHostCount", "LoadBalancer", aws_lb.app.arn_suffix, "TargetGroup", aws_lb_target_group.app.arn_suffix, { stat = "Maximum" }],
        ]
      }
    },
    {
      type   = "metric"
      x      = 0
      y      = 6
      width  = 12
      height = 6
      properties = {
        title  = "App Auto Scaling Group CPU"
        region = data.aws_region.current.region
        view   = "timeSeries"
        stat   = "Average"
        period = 300
        metrics = [
          ["AWS/EC2", "CPUUtilization", "AutoScalingGroupName", aws_autoscaling_group.app.name],
        ]
      }
    },
    {
      type   = "metric"
      x      = 12
      y      = 6
      width  = 12
      height = 6
      properties = {
        title  = "Database CPU, connections and free storage"
        region = data.aws_region.current.region
        view   = "timeSeries"
        period = 300
        metrics = [
          ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.main.identifier, { stat = "Average" }],
          ["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", aws_db_instance.main.identifier, { stat = "Average" }],
          ["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", aws_db_instance.main.identifier, { stat = "Minimum" }],
        ]
      }
    },
  ]
}

resource "aws_cloudwatch_dashboard" "main" {
  count = var.enable_dashboard ? 1 : 0

  dashboard_name = "${local.name_prefix}-overview"
  dashboard_body = jsonencode({ widgets = local.dashboard_widgets })
}
