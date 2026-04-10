##############################################################################
# AWS Cost Optimization Automation — Terraform
#
# Provisions:
#   - S3 bucket        : stores metrics, classification results, audit logs
#   - IAM role/policy  : least-privilege execution role for Lambda
#   - Lambda (x3)      : collect_metrics, classify_resources, execute_actions
#   - Step Functions   : orchestration state machine
#   - SNS (x2)         : approval requests + completion notifications
#   - EventBridge rule : monthly trigger (1st of month, 08:00 UTC)
##############################################################################

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "cost-optimization-automation"
      ManagedBy   = "terraform"
      Owner       = "srikanth-gandikota"
      Environment = "management"
    }
  }
}

# ── Variables ─────────────────────────────────────────────────────────────────

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "ca-central-1"
}

variable "notification_email" {
  description = "Email address to receive approval requests and completion reports"
  type        = string
}

variable "dry_run" {
  description = "Set to true to run without making any changes (safe testing mode)"
  type        = bool
  default     = true
}

variable "lookback_days" {
  description = "Number of days of metrics history to analyze"
  type        = number
  default     = 30
}

variable "cpu_low_threshold" {
  description = "CPU % below which a resource is a delete candidate"
  type        = number
  default     = 5.0
}

variable "cpu_med_threshold" {
  description = "CPU % below which a resource is a right-size candidate"
  type        = number
  default     = 20.0
}

# ── S3 Results Bucket ─────────────────────────────────────────────────────────

resource "aws_s3_bucket" "results" {
  bucket = "cost-optimization-results-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_versioning" "results" {
  bucket = aws_s3_bucket.results.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "results" {
  bucket = aws_s3_bucket.results.id

  rule {
    id     = "expire-old-reports"
    status = "Enabled"
    filter { prefix = "reports/" }
    expiration { days = 365 }
  }
}

resource "aws_s3_bucket_public_access_block" "results" {
  bucket                  = aws_s3_bucket.results.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── SNS Topics ────────────────────────────────────────────────────────────────

resource "aws_sns_topic" "approval" {
  name = "cost-optimization-approval"
}

resource "aws_sns_topic" "notification" {
  name = "cost-optimization-notifications"
}

resource "aws_sns_topic_subscription" "approval_email" {
  topic_arn = aws_sns_topic.approval.arn
  protocol  = "email"
  endpoint  = var.notification_email
}

resource "aws_sns_topic_subscription" "notification_email" {
  topic_arn = aws_sns_topic.notification.arn
  protocol  = "email"
  endpoint  = var.notification_email
}

# ── IAM Role ──────────────────────────────────────────────────────────────────

data "aws_caller_identity" "current" {}

resource "aws_iam_role" "lambda_exec" {
  name = "cost-optimization-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "cost-optimization-policy"
  role = aws_iam_role.lambda_exec.id

  policy = templatefile("${path.module}/../policies/iam_policy.json", {
    results_bucket_name = aws_s3_bucket.results.bucket
  })
}

# ── Lambda — Package Lambda files ─────────────────────────────────────────────

data "archive_file" "collect" {
  type        = "zip"
  source_file = "${path.module}/../lambda/collect_metrics.py"
  output_path = "/tmp/collect_metrics.zip"
}

data "archive_file" "classify" {
  type        = "zip"
  source_file = "${path.module}/../lambda/classify_resources.py"
  output_path = "/tmp/classify_resources.zip"
}

data "archive_file" "execute" {
  type        = "zip"
  source_file = "${path.module}/../lambda/execute_actions.py"
  output_path = "/tmp/execute_actions.zip"
}

# ── Lambda — Shared environment ───────────────────────────────────────────────

locals {
  lambda_env_common = {
    S3_RESULTS_BUCKET    = aws_s3_bucket.results.bucket
    AWS_DEFAULT_REGION   = var.aws_region
    LOOKBACK_DAYS        = tostring(var.lookback_days)
    CPU_LOW_THRESHOLD    = tostring(var.cpu_low_threshold)
    CPU_MED_THRESHOLD    = tostring(var.cpu_med_threshold)
    DRY_RUN              = tostring(var.dry_run)
    SNS_NOTIFICATION_TOPIC = aws_sns_topic.notification.arn
  }
}

# ── Lambda — collect_metrics ──────────────────────────────────────────────────

resource "aws_lambda_function" "collect" {
  filename         = data.archive_file.collect.output_path
  function_name    = "cost-optimization-collect-metrics"
  role             = aws_iam_role.lambda_exec.arn
  handler          = "collect_metrics.lambda_handler"
  runtime          = "python3.12"
  timeout          = 300
  memory_size      = 256
  source_code_hash = data.archive_file.collect.output_base64sha256

  environment {
    variables = local.lambda_env_common
  }
}

# ── Lambda — classify_resources ───────────────────────────────────────────────

resource "aws_lambda_function" "classify" {
  filename         = data.archive_file.classify.output_path
  function_name    = "cost-optimization-classify-resources"
  role             = aws_iam_role.lambda_exec.arn
  handler          = "classify_resources.lambda_handler"
  runtime          = "python3.12"
  timeout          = 120
  memory_size      = 256
  source_code_hash = data.archive_file.classify.output_base64sha256

  environment {
    variables = local.lambda_env_common
  }
}

# ── Lambda — execute_actions ──────────────────────────────────────────────────

resource "aws_lambda_function" "execute" {
  filename         = data.archive_file.execute.output_path
  function_name    = "cost-optimization-execute-actions"
  role             = aws_iam_role.lambda_exec.arn
  handler          = "execute_actions.lambda_handler"
  runtime          = "python3.12"
  timeout          = 600
  memory_size      = 256
  source_code_hash = data.archive_file.execute.output_base64sha256

  environment {
    variables = local.lambda_env_common
  }
}

# ── CloudWatch Log Groups ─────────────────────────────────────────────────────

resource "aws_cloudwatch_log_group" "collect"  {
  name              = "/aws/lambda/${aws_lambda_function.collect.function_name}"
  retention_in_days = 90
}

resource "aws_cloudwatch_log_group" "classify" {
  name              = "/aws/lambda/${aws_lambda_function.classify.function_name}"
  retention_in_days = 90
}

resource "aws_cloudwatch_log_group" "execute"  {
  name              = "/aws/lambda/${aws_lambda_function.execute.function_name}"
  retention_in_days = 90
}

# ── Step Functions — IAM role ─────────────────────────────────────────────────

resource "aws_iam_role" "sfn_exec" {
  name = "cost-optimization-sfn-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sfn_policy" {
  name = "cost-optimization-sfn-policy"
  role = aws_iam_role.sfn_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = [
          aws_lambda_function.collect.arn,
          aws_lambda_function.classify.arn,
          aws_lambda_function.execute.arn,
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = [
          aws_sns_topic.approval.arn,
          aws_sns_topic.notification.arn,
        ]
      }
    ]
  })
}

# ── Step Functions — State machine ────────────────────────────────────────────

resource "aws_sfn_state_machine" "pipeline" {
  name     = "cost-optimization-pipeline"
  role_arn = aws_iam_role.sfn_exec.arn

  definition = templatefile("${path.module}/../stepfunctions/approval_workflow.json", {
    CollectMetricsLambdaArn   = aws_lambda_function.collect.arn
    ClassifyResourcesLambdaArn = aws_lambda_function.classify.arn
    ExecuteActionsLambdaArn   = aws_lambda_function.execute.arn
    ApprovalSNSTopicArn       = aws_sns_topic.approval.arn
    NotificationSNSTopicArn   = aws_sns_topic.notification.arn
  })
}

# ── EventBridge — Monthly trigger ─────────────────────────────────────────────

resource "aws_cloudwatch_event_rule" "monthly" {
  name                = "cost-optimization-monthly-trigger"
  description         = "Triggers cost optimization pipeline on the 1st of every month at 08:00 UTC"
  schedule_expression = "cron(0 8 1 * ? *)"
}

resource "aws_iam_role" "events_exec" {
  name = "cost-optimization-events-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "events_policy" {
  name = "cost-optimization-events-policy"
  role = aws_iam_role.events_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["states:StartExecution"]
      Resource = aws_sfn_state_machine.pipeline.arn
    }]
  })
}

resource "aws_cloudwatch_event_target" "sfn" {
  rule      = aws_cloudwatch_event_rule.monthly.name
  target_id = "cost-optimization-pipeline"
  arn       = aws_sfn_state_machine.pipeline.arn
  role_arn  = aws_iam_role.events_exec.arn
}

# ── Outputs ───────────────────────────────────────────────────────────────────

output "s3_results_bucket" {
  description = "S3 bucket storing all reports and audit logs"
  value       = aws_s3_bucket.results.bucket
}

output "state_machine_arn" {
  description = "Step Functions state machine ARN"
  value       = aws_sfn_state_machine.pipeline.arn
}

output "approval_topic_arn" {
  description = "SNS topic for approval notifications"
  value       = aws_sns_topic.approval.arn
}

output "dry_run_mode" {
  description = "Whether dry-run mode is active"
  value       = var.dry_run
}
