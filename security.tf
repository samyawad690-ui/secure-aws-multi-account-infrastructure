# Security layer (owner: Haitham Mohamed): account audit trail, secure log
# storage, and optional threat-detection services.
#
# This file consumes the other layers; it does not modify them.
#
# Reused from network.tf:
#   local.name_prefix, local.vpc_cidr, local.any_ipv4, local.app_port
#   aws_vpc.main, aws_security_group.alb / .app / .db
#   data.aws_region.current
# Reused from compute.tf:
#   aws_lb.app, aws_lb_target_group.app, aws_autoscaling_group.app,
#   var.compute_instance_profile_name (left null: no SSM instance profile yet)
# Reused from data.tf:
#   aws_db_instance.main
#
# Cost position: on by default are CloudTrail management events (free), the S3
# log bucket (pennies), and, from monitoring.tf, the five CloudWatch alarms, the
# two EventBridge detection rules and the dashboard. GuardDuty and Security Hub
# default to false because both start billing after their trial; ALB access logs
# and VPC Flow Logs are also off by default. AWS Config and AWS WAF are
# intentionally not implemented; see docs/security-monitoring.md for the
# reasoning.

# --- Security inputs ----------------------------------------------------------
# Kept here, as compute.tf and data.tf do, so this branch changes only its own
# files. Move these into variables.tf at integration time if the team prefers.

variable "enable_cloudtrail" {
  description = "Create the single multi-region CloudTrail trail. Management events are free; data events are not enabled. The S3 log bucket exists either way."
  type        = bool
  default     = true
}

variable "cloudtrail_log_retention_days" {
  description = "Days before CloudTrail and (optional) VPC Flow Log objects expire from the log bucket. 90 matches CloudTrail's own event history window."
  type        = number
  default     = 90

  validation {
    condition     = var.cloudtrail_log_retention_days >= 7 && var.cloudtrail_log_retention_days <= 3653
    error_message = "cloudtrail_log_retention_days must be between 7 and 3653 days."
  }
}

variable "enable_guardduty" {
  description = "Enable GuardDuty. Free for the 30-day trial, then billed on analysed VPC Flow Logs, DNS and CloudTrail volume. Off until the Team Lead approves the cost."
  type        = bool
  default     = false
}

variable "enable_security_hub" {
  description = "Enable Security Hub without subscribing to any standard. Free for the 30-day trial, then billed per ingested finding/check. Off until the Team Lead approves the cost."
  type        = bool
  default     = false
}

variable "enable_alb_access_logs" {
  description = "Send ALB access logs to the shared audit bucket. Delivery is free and only S3 storage is billed, but it is off by default: compute.tf (owner: Moaaz) reads this flag, and it is enabled only for the demo or when HTTP-level auditing is required."
  type        = bool
  default     = false
}

# --- Shared identifiers -------------------------------------------------------
# data.aws_region.current is declared once in network.tf and reused here.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # Globally unique because of the account ID suffix.
  logs_bucket_name = "${local.name_prefix}-logs-${local.account_id}"

  cloudtrail_name = "${local.name_prefix}-trail"
  cloudtrail_arn  = "arn:${data.aws_partition.current.partition}:cloudtrail:${data.aws_region.current.region}:${local.account_id}:trail/${local.cloudtrail_name}"

  # Two prefixes in one bucket: CloudTrail under cloudtrail/, VPC Flow Logs
  # (network.tf, off by default) at the bucket root as AWSLogs/.
  cloudtrail_prefix = "cloudtrail"

  # aws:SourceArn for the VPC Flow Logs delivery service. AWS documents this as
  # the wildcard ARN of the logs service, not the VPC ARN: the S3 delivery
  # request is made by delivery.logs.amazonaws.com and does not carry the flow
  # log resource ARN, so a VPC-specific ARN would block delivery.
  logs_service_arn = "arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.region}:${local.account_id}:*"

  # aws:SourceArn for ALB access-log delivery: load balancers in this account
  # and region. The name is a wildcard because referencing aws_lb.app here
  # would make the bucket policy depend on the ALB, which already depends on
  # this policy.
  elb_access_logs_source_arn = "arn:${data.aws_partition.current.partition}:elasticloadbalancing:${data.aws_region.current.region}:${local.account_id}:loadbalancer/*"
}

# --- Log bucket ---------------------------------------------------------------
# One bucket for the audit trail and, later, VPC Flow Logs. Public access is
# blocked, TLS is enforced by policy, objects are versioned and expire after
# cloudtrail_log_retention_days. SSE-S3 is used instead of KMS because a customer
# managed key costs about 1 USD per month while adding nothing to the demo.

resource "aws_s3_bucket" "logs" {
  bucket = local.logs_bucket_name

  tags = {
    Name    = local.logs_bucket_name
    Purpose = "audit-and-network-logs"
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket = aws_s3_bucket.logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# BucketOwnerPreferred, not BucketOwnerEnforced: CloudTrail and the VPC Flow Logs
# delivery service send the bucket-owner-full-control ACL header, which the
# bucket policy requires; ALB log delivery also applies an ACL, so ACLs must stay
# enabled for it. ACLs stay effectively unused because the bucket is private and
# only those services can write.
resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    object_ownership = "BucketOwnerPreferred"
  }
}

resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    # No bucket_key_enabled here: S3 Bucket Keys only apply to SSE-KMS. With
    # SSE-S3 there is no KMS data key to reduce, so the attribute is invalid
    # for this configuration.
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "expire-audit-logs"
    status = "Enabled"

    filter {}

    expiration {
      days = var.cloudtrail_log_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.logs]
}

data "aws_iam_policy_document" "logs" {
  # Any request that is not over TLS is rejected, including console uploads.
  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.logs.arn,
      "${aws_s3_bucket.logs.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # CloudTrail needs GetBucketAcl on the bucket and PutObject only under its own
  # prefix, restricted to this account and this trail.
  statement {
    sid    = "CloudTrailAclCheck"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.logs.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_arn]
    }
  }

  statement {
    sid    = "CloudTrailWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/${local.cloudtrail_prefix}/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }

  # Reserved for VPC Flow Logs (network.tf, var.enable_flow_logs). The delivery
  # path is fixed at the bucket root, so it gets its own prefix. Together with
  # aws:SourceAccount, aws:SourceArn is the wildcard ARN of the logs service as
  # documented by AWS; it cannot name the VPC (see the comment in locals).
  statement {
    sid    = "FlowLogsAclCheck"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.logs.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.logs_service_arn]
    }
  }

  statement {
    sid    = "FlowLogsWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.logs_service_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }

  # ALB access logs (compute.tf, var.enable_alb_access_logs). Delivery itself is
  # free; only the S3 storage is billed, and it shares this bucket's lifecycle
  # rule. AWS documents aws:SourceArn (load balancer ARN pattern) for scoping
  # the ELB log delivery principal, so that is the condition used here; no
  # account condition is added because AWS does not document aws:SourceAccount
  # for this delivery path. The s3:x-amz-acl condition is also left out: the
  # standard ALB logging policy does not require it, and requiring the header
  # could block delivery.
  statement {
    sid    = "ElbAccessLogsWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["logdelivery.elasticloadbalancing.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/alb/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.elb_access_logs_source_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  bucket = aws_s3_bucket.logs.id
  policy = data.aws_iam_policy_document.logs.json

  # The bucket must be private before the policy lands.
  depends_on = [aws_s3_bucket_public_access_block.logs]
}

# --- CloudTrail ---------------------------------------------------------------
# One account trail. Multi-region so that an API call in another region is not
# missed. Log file validation makes tampering detectable. Data events (S3 object
# level, Lambda invocations) are deliberately not selected: they are billed per
# event and the demo does not need them. Insights is not enabled either.

resource "aws_cloudtrail" "main" {
  count = var.enable_cloudtrail ? 1 : 0

  name                          = local.cloudtrail_name
  s3_bucket_name                = aws_s3_bucket.logs.id
  s3_key_prefix                 = local.cloudtrail_prefix
  include_global_service_events = true
  is_multi_region_trail         = true
  enable_log_file_validation    = true
  enable_logging                = true

  # No CloudWatch Logs delivery and no SNS topic on the trail: both add ingestion
  # or delivery surface that this project does not need. Alerts are handled by
  # EventBridge rules in monitoring.tf, which are free for AWS service events.
  tags = {
    Name = local.cloudtrail_name
  }

  depends_on = [aws_s3_bucket_policy.logs]
}

# --- GuardDuty (optional) -----------------------------------------------------
# Continuous threat detection over VPC Flow Logs, DNS logs and CloudTrail.
# Not enabled by default: after the 30-day trial it is billed on the volume of
# those sources, which the Team Lead has not approved.

resource "aws_guardduty_detector" "main" {
  count = var.enable_guardduty ? 1 : 0

  enable                       = true
  finding_publishing_frequency = "SIX_HOURS"

  tags = {
    Name = "${local.name_prefix}-guardduty"
  }
}

# --- Security Hub (optional) --------------------------------------------------
# Account-level findings aggregation. enable_default_standards = false keeps the
# paid standard checks off; findings from GuardDuty are still aggregated when
# GuardDuty is enabled. Not enabled by default.

resource "aws_securityhub_account" "main" {
  count = var.enable_security_hub ? 1 : 0

  enable_default_standards = false
}

# --- Outputs ------------------------------------------------------------------
# Declared in this file (not outputs.tf, which belongs to the Team Lead) so the
# layer stays self-contained. Move them to outputs.tf at integration time if the
# team prefers one outputs file.

output "logs_bucket_arn" {
  description = "ARN of the shared audit log bucket (CloudTrail, VPC Flow Logs, ALB access logs). Pass it to var.flow_logs_bucket_arn to enable flow logs."
  value       = aws_s3_bucket.logs.arn
}

output "logs_bucket_name" {
  description = "Name of the shared audit log bucket."
  value       = aws_s3_bucket.logs.id
}

output "cloudtrail_trail_arn" {
  description = "ARN of the CloudTrail trail, or null when enable_cloudtrail is false."
  value       = var.enable_cloudtrail ? aws_cloudtrail.main[0].arn : null
}

output "alerts_topic_arn" {
  description = "ARN of the SNS topic that receives alarm and detection-rule notifications."
  value       = aws_sns_topic.alerts.arn
}
