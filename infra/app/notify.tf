# 알림(SNS · Discord Lambda · 규칙) · 사용량 감시 · 예산

# 사람이 넣는 String — 리포 · plan 에 값이 보이지 않게 sensitive 로 감싼다.
data "aws_ssm_parameter" "alert_email" {
  name = "/readerboard/alerts/email"
}

data "aws_ssm_parameter" "mention_user_id" {
  name = "/readerboard/discord/mention-user-id"
}

locals {
  alert_email = sensitive(data.aws_ssm_parameter.alert_email.value)

  # SecureString 은 Terraform 이 읽지 않는다 — 이름만 알고 함수가 실행 때 읽는다.
  webhook_param     = "/readerboard/discord/webhook-url"
  algolia_key_param = "/readerboard/algolia/usage-key"
  ssm_arn           = "arn:aws:ssm:${local.region}:${local.acct}:parameter"
}

# ---------------------------------------------------------------- SNS (이메일)

resource "aws_sns_topic" "alerts" {
  name = "readerboard-alerts"
}

resource "aws_sns_topic_subscription" "alert_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = local.alert_email
}

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "PipelineFailureRule"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.pipeline_failure.arn]
    }
  }

  statement {
    sid       = "Alarms"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:cloudwatch:${local.region}:${local.acct}:alarm:readerboard-*"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

# ---------------------------------------------------------------- 알림 Lambda (Discord)

data "aws_iam_policy_document" "notify" {
  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["${local.ssm_arn}${local.webhook_param}"]
  }

  statement {
    actions   = ["kms:Decrypt"]
    resources = ["arn:aws:kms:${local.region}:${local.acct}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
  }
}

# 메모리 256MB: 콜드 스타트마다 웹훅을 SSM 에서 읽는데(boto3 import · 클라이언트 생성이 CPU 에 묶임) 128MB 에선
# 첫 호출이 6.4초(2026-12-09 실측)라 10초 제한에 여유가 없다. 알람은 드물어 거의 매번 콜드다.
module "notify" {
  source = "../modules/lambda"

  name               = "readerboard-notify"
  package            = var.packages["notify"]
  handler            = "discord_notify.handler"
  architecture       = "arm64"
  timeout            = 10
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.notify.json
  log_retention_days = 365

  environment = {
    DISCORD_WEBHOOK_PARAM   = local.webhook_param
    DISCORD_MENTION_USER_ID = sensitive(data.aws_ssm_parameter.mention_user_id.value)
    # RUN_LOCK 안내 문구가 가리키는 테이블
    CONTEST_2026_TABLE = "readerboard-contest-2026"
  }
}

# ---------------------------------------------------------------- 규칙 → Discord (+ 실패는 이메일)

resource "aws_cloudwatch_event_rule" "pipeline_failure" {
  name = "readerboard-pipeline-failure"

  event_pattern = jsonencode({
    source      = ["aws.states"]
    detail-type = ["Step Functions Execution Status Change"]
    detail = {
      status          = ["FAILED", "TIMED_OUT", "ABORTED"]
      stateMachineArn = [{ prefix = "arn:aws:states:${local.region}:${local.acct}:stateMachine:readerboard-" }]
    }
  })
}

resource "aws_cloudwatch_event_rule" "alarm_state" {
  name = "readerboard-alarm-state"

  event_pattern = jsonencode({
    source      = ["aws.cloudwatch"]
    detail-type = ["CloudWatch Alarm State Change"]
    resources   = [{ prefix = "arn:aws:cloudwatch:${local.region}:${local.acct}:alarm:readerboard-" }]
  })
}

locals {
  notify_rules = {
    pipeline-failure = aws_cloudwatch_event_rule.pipeline_failure
    alarm-state      = aws_cloudwatch_event_rule.alarm_state
  }
}

resource "aws_cloudwatch_event_target" "notify" {
  for_each = local.notify_rules

  rule      = each.value.name
  target_id = "discord"
  arn       = module.notify.arn
}

resource "aws_lambda_permission" "notify" {
  for_each = local.notify_rules

  statement_id  = "events-${each.key}"
  action        = "lambda:InvokeFunction"
  function_name = module.notify.function_name
  principal     = "events.amazonaws.com"
  source_arn    = each.value.arn
}

# 옛 규칙과 같은 이메일 기록 (InputTransformer 모양 그대로, 이름만 Readerboard)
resource "aws_cloudwatch_event_target" "pipeline_failure_email" {
  rule      = aws_cloudwatch_event_rule.pipeline_failure.name
  target_id = "email"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      cause  = "$.detail.cause"
      error  = "$.detail.error"
      exec   = "$.detail.executionArn"
      name   = "$.detail.name"
      sm     = "$.detail.stateMachineArn"
      status = "$.detail.status"
      time   = "$.time"
    }
    input_template = "{\"alert\":\"Readerboard pipeline <status>\",\"stateMachine\":<sm>,\"status\":<status>,\"time\":<time>,\"execution\":<name>,\"error\":<error>,\"cause\":<cause>,\"console\":\"https://${local.region}.console.aws.amazon.com/states/home?region=${local.region}#/v2/executions/details/<exec>\"}"
  }
}

# ---------------------------------------------------------------- 사용량 감시

# 옛 novelflow-usage-watch-role 과 같은 범위, 새 이름으로
data "aws_iam_policy_document" "usage_watch" {
  statement {
    actions = ["apigateway:GET"]
    resources = [
      "arn:aws:apigateway:${local.region}::/usageplans/${aws_api_gateway_usage_plan.web.id}",
      "arn:aws:apigateway:${local.region}::/usageplans/${aws_api_gateway_usage_plan.web.id}/usage",
    ]
  }

  # 두 API 모두 리소스 수준 권한이 없다.
  statement {
    actions   = ["cloudwatch:GetMetricStatistics", "freetier:GetFreeTierUsage"]
    resources = ["*"]
  }

  statement {
    actions   = ["budgets:ViewBudget"]
    resources = ["arn:aws:budgets::${local.acct}:budget/${aws_budgets_budget.monthly.name}"]
  }

  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["${local.ssm_arn}${local.algolia_key_param}"]
  }

  statement {
    actions   = ["kms:Decrypt"]
    resources = ["arn:aws:kms:${local.region}:${local.acct}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
  }

  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.notify.arn]
  }
}

module "usage_watch" {
  source = "../modules/lambda"

  name               = "readerboard-usage-watch"
  package            = var.packages["usage-watch"]
  handler            = "usage_watch.handler"
  architecture       = "arm64"
  timeout            = 60
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.usage_watch.json
  log_retention_days = 365

  environment = {
    NOTIFY_FUNCTION         = module.notify.function_name
    API_USAGE_PLAN_ID       = aws_api_gateway_usage_plan.web.id
    CF_DISTRIBUTION_ID      = aws_cloudfront_distribution.web.id
    ALGOLIA_APP_ID          = var.algolia_app_id
    ALGOLIA_USAGE_KEY_PARAM = local.algolia_key_param
    BUDGET_NAME             = aws_budgets_budget.monthly.name
  }
}

resource "aws_scheduler_schedule_group" "readerboard" {
  name = "readerboard"
}

data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.acct]
    }
  }
}

resource "aws_iam_role" "usage_watch_scheduler" {
  name                 = "readerboard-usage-watch-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.scheduler_assume.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "usage_watch_scheduler" {
  name = "invoke"
  role = aws_iam_role.usage_watch_scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = module.usage_watch.arn
    }]
  })
}

# 옛 novelflow-usage-watch 와 같은 시각 (재시도는 기본값 185회 · 24시간으로 옛 것과 같다)
resource "aws_scheduler_schedule" "usage_watch" {
  name                         = "usage-watch"
  group_name                   = aws_scheduler_schedule_group.readerboard.name
  schedule_expression          = "cron(30 9 * * ? *)"
  schedule_expression_timezone = "Asia/Seoul"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = module.usage_watch.arn
    role_arn = aws_iam_role.usage_watch_scheduler.arn
    input    = "{}"
  }
}

# ---------------------------------------------------------------- 제시간 감시 (2026-12-11)
# 데일리 21:10 · 공모전 00:30 에 그 밤 실행이 끝나지 않았으면 멘션 — 실패는 실패 알림이 알리지만 느린 밤은 알림이 없었다.

locals {
  deadline_machines = [aws_sfn_state_machine.daily.arn, aws_sfn_state_machine.contest_2026.arn]
}

data "aws_iam_policy_document" "deadline_watch" {
  statement {
    actions   = ["states:ListExecutions"]
    resources = local.deadline_machines
  }

  statement {
    actions   = ["states:DescribeExecution", "states:GetExecutionHistory"]
    resources = [for arn in local.deadline_machines : "${replace(arn, ":stateMachine:", ":execution:")}:*"]
  }

  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.notify.arn]
  }
}

module "deadline_watch" {
  source = "../modules/lambda"

  name               = "readerboard-deadline-watch"
  package            = var.packages["deadline-watch"]
  handler            = "deadline_watch.handler"
  architecture       = "arm64"
  timeout            = 60
  memory_size        = 128
  policy_json        = data.aws_iam_policy_document.deadline_watch.json
  log_retention_days = 365

  environment = {
    NOTIFY_FUNCTION            = module.notify.function_name
    DAILY_STATE_MACHINE        = aws_sfn_state_machine.daily.arn
    CONTEST_2026_STATE_MACHINE = aws_sfn_state_machine.contest_2026.arn
  }
}

resource "aws_iam_role" "deadline_watch_scheduler" {
  name                 = "readerboard-deadline-watch-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.scheduler_assume.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "deadline_watch_scheduler" {
  name = "invoke"
  role = aws_iam_role.deadline_watch_scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = module.deadline_watch.arn
    }]
  })
}

# 공모전 수집을 끝낼 때(OPERATIONS 「공모전 수집 종료」) contest-2026 항목도 지운다.
resource "aws_scheduler_schedule" "deadline_watch" {
  for_each = {
    daily          = "cron(10 21 * * ? *)"
    "contest-2026" = "cron(30 0 * * ? *)"
  }

  name                         = "deadline-${each.key}"
  group_name                   = aws_scheduler_schedule_group.readerboard.name
  schedule_expression          = each.value
  schedule_expression_timezone = "Asia/Seoul"
  state                        = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = module.deadline_watch.arn
    role_arn = aws_iam_role.deadline_watch_scheduler.arn
    input    = jsonencode({ pipeline = each.key })

    retry_policy {
      maximum_event_age_in_seconds = 900 # 마감 알림은 늦으면 뜻이 없다
      maximum_retry_attempts       = 185
    }
  }
}

# ---------------------------------------------------------------- 예산

resource "aws_budgets_budget" "monthly" {
  name         = "readerboard-monthly"
  budget_type  = "COST"
  limit_amount = "5.0"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [
      { type = "ACTUAL", threshold = 80 },
      { type = "ACTUAL", threshold = 100 },
      { type = "ACTUAL", threshold = 400 },
      { type = "FORECASTED", threshold = 80 },
    ]
    content {
      notification_type          = notification.value.type
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [local.alert_email]
    }
  }
}

# ---------------------------------------------------------------- 출력 (ARN 은 계정 ID 를 담아 가린다)

output "notify_function_arn" {
  value     = module.notify.arn
  sensitive = true
}

output "alerts_topic_arn" {
  value     = aws_sns_topic.alerts.arn
  sensitive = true
}

output "schedule_group_name" {
  value = aws_scheduler_schedule_group.readerboard.name
}
