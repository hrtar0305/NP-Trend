# 데일리 파이프라인(수집 · 적재 · 검색 동기화) — 3단계에서 옛 것 옆에 새로 만든다.
# 설정 값은 인벤토리 §1 · §4 · §5 · §7 · §8 그대로, 이름만 새것. 권한은 코드가 실제로 부르는 것만(옛 역할의 관리형 정책은 참고하지 않음).

locals {
  # data 스택 리소스는 이름 규칙으로 조합한다(데이터 소스로 조회하지 않음 — Global Constraints). contest2026.tf 도 쓴다.
  daily_bucket          = "readerboard-daily-${local.acct}"
  raw_bucket            = "readerboard-raw-html-${local.acct}"
  daily_ranks_table     = "readerboard-daily-ranks"
  episode_history_table = "readerboard-episode-history"
  episode_checks_table  = "readerboard-episode-checks" # 코드 기본값과 같다(R4 확인 표지)
  ecr_registry          = "${local.acct}.dkr.ecr.${local.region}.amazonaws.com"
  kms_key_arns          = "arn:aws:kms:${local.region}:${local.acct}:key/*"

  # SecureString 이름만(값은 함수가 실행 때 읽는다). 쿠키는 데일리가 매일 21시에 쓰고 상세 파서 · 공모전 수집기가 읽는다.
  novelpia_id_param       = "/readerboard/novelpia/id"
  novelpia_password_param = "/readerboard/novelpia/password"
  auth_cookie_param       = "/readerboard/daily/auth-cookies"
  algolia_admin_key_param = "/readerboard/algolia/admin-key"

  state_machine_arn = "arn:aws:states:${local.region}:${local.acct}:stateMachine"
}

# SSM SecureString 복호화(KMS 는 SSM 을 거칠 때만)
data "aws_iam_policy_document" "kms_via_ssm" {
  statement {
    actions   = ["kms:Decrypt"]
    resources = [local.kms_key_arns]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "states_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.acct]
    }
  }
}

# ---------------------------------------------------------------- 큐

# 상세 파서 결과 → consolidate (옛 np-trend-crawler-queue). 상태 머신이 첫 단계에서 purge 한다.
resource "aws_sqs_queue" "daily_details" {
  name                       = "readerboard-daily-details"
  visibility_timeout_seconds = 60
  message_retention_seconds  = 345600
  max_message_size           = 262144
  sqs_managed_sse_enabled    = true
}

# 데일리 스케줄이 상태 머신을 시작하지 못한 이벤트 (옛 np-trend-crawler-dlq)
resource "aws_sqs_queue" "daily_schedule_dlq" {
  name                       = "readerboard-daily-schedule-dlq"
  visibility_timeout_seconds = 30
  message_retention_seconds  = 345600
  max_message_size           = 262144
  sqs_managed_sse_enabled    = true
}

# 검색 동기화 ESM 이 재시도를 다 쓴 스트림 묶음 (옛 np-trend-data-pipeline-dlq)
resource "aws_sqs_queue" "search_sync_dlq" {
  name                       = "readerboard-search-sync-dlq"
  visibility_timeout_seconds = 30
  message_retention_seconds  = 345600
  max_message_size           = 1048576
  sqs_managed_sse_enabled    = true
}

# ---------------------------------------------------------------- 크롤러 Lambda 2개 (zip 하나를 공유, 핸들러만 다름)

locals {
  # 브라우저 로그인 대체 경로(DECISIONS 2026-12-09): 2026-12-09 까지 운영한 Playwright 이미지를 digest 로 고정한다.
  # 다시 빌드하지 않는다(Dockerfile 은 지웠다). ECR 수명 주기는 최신 2개를 남기고 새로 푸시하지 않으므로 지워지지 않는다.
  crawler_browser_image = "${local.ecr_registry}/readerboard/crawler@sha256:1d4da86a6108e79d4be2597b63ab4106b295e82b0daef37bcdfe0c38889a31ff"
  # 세 함수가 같은 Config(crawler/app.py)를 읽는다 — 한 벌로 넘긴다.
  crawler_env = {
    TZ                      = "Asia/Seoul" # Dockerfile 이 두던 값 — 코드가 지역 시간에 기대는 곳이 있어도 동작이 같게
    SQS_QUEUE_URL           = aws_sqs_queue.daily_details.url
    RAW_HTML_BUCKET         = local.raw_bucket
    EPISODE_HISTORY_TABLE   = local.episode_history_table
    NOVELPIA_ID_PARAM       = local.novelpia_id_param
    NOVELPIA_PASSWORD_PARAM = local.novelpia_password_param
    AUTH_COOKIE_PARAM       = local.auth_cookie_param
  }
}

data "aws_iam_policy_document" "daily_get_ranking" {
  # get_credentials: get_parameters(Names=[id, password]) — 복수형
  statement {
    actions = ["ssm:GetParameters"]
    resources = [
      "${local.ssm_arn}${local.novelpia_id_param}",
      "${local.ssm_arn}${local.novelpia_password_param}",
    ]
  }

  # _store_auth_cookies(get_ranking_list 에서만 부름): put_parameter(SecureString, Overwrite)
  statement {
    actions   = ["ssm:PutParameter"]
    resources = ["${local.ssm_arn}${local.auth_cookie_param}"]
  }

  # 읽기는 Decrypt, SecureString 쓰기는 Encrypt(Standard) · GenerateDataKey(Advanced — Intelligent-Tiering 이 4KB 를 넘기면 올림)
  statement {
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [local.kms_key_arns]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
  }
}

module "daily_get_ranking" {
  source = "../modules/lambda"

  name               = "readerboard-daily-get-ranking"
  package            = var.packages["crawler"]
  handler            = "app.get_ranking_list"
  architecture       = "x86_64"
  timeout            = 300
  memory_size        = 256 # 1024 는 Chromium 몫이었다(최대 사용 643MB)
  policy_json        = data.aws_iam_policy_document.daily_get_ranking.json
  log_retention_days = 365
  environment        = local.crawler_env
}

# requests 로그인이 LoginFailed 로 끝나면 상태 머신이 이 함수로 다시 받는다(crawler/daily.asl.json GetRankingWithBrowser).
# 입출력 · SSM 쿠키 저장 · 권한은 위 함수와 같다. 지켜보는 기간(~2026-12-24) 뒤 걷는다 — 스펙 1.1a.
module "daily_get_ranking_browser" {
  source = "../modules/lambda"

  name               = "readerboard-daily-get-ranking-browser"
  image_uri          = local.crawler_browser_image
  image_command      = ["app.get_ranking_list"]
  architecture       = "x86_64"
  timeout            = 300
  memory_size        = 1024
  policy_json        = data.aws_iam_policy_document.daily_get_ranking.json
  log_retention_days = 365
  environment        = local.crawler_env
}

data "aws_iam_policy_document" "daily_get_novel_data" {
  source_policy_documents = [data.aws_iam_policy_document.kms_via_ssm.json]

  # _load_auth_cookies: get_parameter(Name="이름:버전") — 버전 지정 이름도 같은 매개변수다
  statement {
    actions = ["ssm:GetParameter"]
    resources = [
      "${local.ssm_arn}${local.auth_cookie_param}",
      "${local.ssm_arn}${local.auth_cookie_param}:*",
    ]
  }

  # _update_history → episode_history.update_record: get_item(ConsistentRead) · 조건부 put_item
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.episode_history_table}"]
  }

  # update_record(checks=): 바뀌지 않은 밤의 확인 표지(R4)
  statement {
    actions   = ["dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.episode_checks_table}"]
  }

  # _update_history: 연재 기록 원본 episode-history/{date}/{id}.json.gz
  statement {
    actions   = ["s3:PutObject"]
    resources = ["arn:aws:s3:::${local.raw_bucket}/episode-history/*"]
  }

  # parse_novel_details: 결과를 큐로
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.daily_details.arn]
  }
}

module "daily_get_novel_data" {
  source = "../modules/lambda"

  name               = "readerboard-daily-get-novel-data"
  package            = var.packages["crawler"]
  handler            = "app.parse_novel_details"
  architecture       = "x86_64"
  timeout            = 300
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.daily_get_novel_data.json
  log_retention_days = 365
  environment        = local.crawler_env
}

# ---------------------------------------------------------------- consolidate

data "aws_iam_policy_document" "daily_consolidate" {
  # receive_message · delete_message_batch(권한 이름은 DeleteMessage)
  statement {
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage"]
    resources = [aws_sqs_queue.daily_details.arn]
  }

  # _load_previous_day_views: 전날 {date}.jsonl 읽기, 업로드: {date}.jsonl 쓰기
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.daily_bucket}/*"]
  }

  # _upload_raw_bundle: raw/{date}.jsonl.zst
  statement {
    actions   = ["s3:PutObject"]
    resources = ["arn:aws:s3:::${local.raw_bucket}/raw/*"]
  }

  # _notify: 품질 경고
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.notify.arn]
  }
}

module "daily_consolidate" {
  source = "../modules/lambda"

  name               = "readerboard-daily-consolidate"
  package            = var.packages["daily-consolidate"]
  handler            = "consolidate_data.handler"
  architecture       = "x86_64"
  timeout            = 300
  memory_size        = 1769
  policy_json        = data.aws_iam_policy_document.daily_consolidate.json
  log_retention_days = 365

  environment = {
    S3_BUCKET_NAME  = local.daily_bucket
    RAW_HTML_BUCKET = local.raw_bucket
    RAW_HTML_PREFIX = "raw"
    SQS_QUEUE_URL   = aws_sqs_queue.daily_details.url
    NOTIFY_FUNCTION = module.notify.function_name
  }
}

# ---------------------------------------------------------------- 적재 (데일리 버킷 → 테이블)

data "aws_iam_policy_document" "daily_ingest" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${local.daily_bucket}/*"]
  }

  # batch_writer(put · delete) = BatchWriteItem, STATS · RSNAP · AVAILABLE_DATES = PutItem · GetItem,
  # 잔존 행 정리 = DateRankIndex query
  statement {
    actions = ["dynamodb:BatchWriteItem", "dynamodb:PutItem", "dynamodb:GetItem", "dynamodb:Query"]
    resources = [
      "${local.ddb_table_arn}/${local.daily_ranks_table}",
      "${local.ddb_table_arn}/${local.daily_ranks_table}/index/DateRankIndex",
    ]
  }
}

module "daily_ingest" {
  source = "../modules/lambda"

  name               = "readerboard-daily-ingest"
  package            = var.packages["daily-ingest"]
  handler            = "data_ingestion.lambda_handler"
  architecture       = "x86_64"
  timeout            = 30
  memory_size        = 128
  policy_json        = data.aws_iam_policy_document.daily_ingest.json
  log_retention_days = 365

  environment = {
    DYNAMODB_TABLE_NAME = local.daily_ranks_table
  }
}

moved {
  from = aws_lambda_permission.daily_ingest_s3[0]
  to   = aws_lambda_permission.daily_ingest_s3
}

moved {
  from = aws_s3_bucket_notification.daily[0]
  to   = aws_s3_bucket_notification.daily
}

moved {
  from = aws_lambda_event_source_mapping.search_sync[0]
  to   = aws_lambda_event_source_mapping.search_sync
}

resource "aws_lambda_permission" "daily_ingest_s3" {
  statement_id   = "s3-daily-bucket"
  action         = "lambda:InvokeFunction"
  function_name  = module.daily_ingest.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = "arn:aws:s3:::${local.daily_bucket}"
  source_account = local.acct
}

# 옛 np-trend-data-ranking 과 같이 필터 없이 ObjectCreated:* (코드가 .jsonl · .csv 외는 건너뛴다)
resource "aws_s3_bucket_notification" "daily" {
  bucket = local.daily_bucket

  lambda_function {
    lambda_function_arn = module.daily_ingest.arn
    events              = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_lambda_permission.daily_ingest_s3]
}

# ---------------------------------------------------------------- 검색 동기화 (테이블 스트림 → Algolia)

data "aws_iam_policy_document" "search_sync" {
  source_policy_documents = [data.aws_iam_policy_document.kms_via_ssm.json]

  # Algolia 관리 키(컨테이너당 한 번)
  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["${local.ssm_arn}${local.algolia_admin_key_param}"]
  }

  # ESM 이 함수 역할로 스트림을 읽는다. 스트림 ARN 은 테이블을 다시 만들면 바뀌어 접미를 * 로 둔다.
  statement {
    actions   = ["dynamodb:DescribeStream", "dynamodb:GetRecords", "dynamodb:GetShardIterator"]
    resources = ["${local.ddb_table_arn}/${local.daily_ranks_table}/stream/*"]
  }

  # 리소스 수준 권한이 없다
  statement {
    actions   = ["dynamodb:ListStreams"]
    resources = ["*"]
  }

  # ESM 실패 대상도 함수 역할로 보낸다
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.search_sync_dlq.arn]
  }
}

module "search_sync" {
  source = "../modules/lambda"

  name         = "readerboard-search-sync"
  package      = var.packages["search-sync"]
  handler      = "update_search_index.lambda_handler"
  architecture = "x86_64"
  timeout      = 30
  # 옛 함수는 실제 배치에서 107~110MB 였고, SSM 을 읽는 boto3 가 더해져 빈 이벤트만으로 118MB 를 쓴다(2026-12-09 실측).
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.search_sync.json
  log_retention_days = 365

  environment = {
    ALGOLIA_APP_ID          = var.algolia_app_id
    ALGOLIA_INDEX_NAME      = "novels_and_authors"
    ALGOLIA_ADMIN_KEY_PARAM = local.algolia_admin_key_param
  }
}

# 스트림 ARN 만 데이터 소스로 읽는 예외(Global Constraints)
data "aws_dynamodb_table" "daily_ranks" {
  name = local.daily_ranks_table
}

resource "aws_lambda_event_source_mapping" "search_sync" {
  event_source_arn                   = data.aws_dynamodb_table.daily_ranks.stream_arn
  function_name                      = module.search_sync.arn
  starting_position                  = "LATEST"
  batch_size                         = 100
  maximum_batching_window_in_seconds = 0
  maximum_retry_attempts             = 3
  bisect_batch_on_function_error     = false

  destination_config {
    on_failure {
      destination_arn = aws_sqs_queue.search_sync_dlq.arn
    }
  }

  # 스트림 읽기 · DLQ 권한이 먼저 있어야 ESM 이 만들어진다
  depends_on = [module.search_sync]
}

# ---------------------------------------------------------------- 상태 머신

# 상세 Express — 소설 1편당 get-novel-data 1회(Map 동시 20)
resource "aws_cloudwatch_log_group" "daily_details" {
  name              = "/aws/vendedlogs/states/readerboard-daily-details"
  retention_in_days = 30
}

resource "aws_iam_role" "daily_details_sfn" {
  name                 = "readerboard-daily-details-sfn"
  assume_role_policy   = data.aws_iam_policy_document.states_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "daily_details_sfn" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.daily_get_novel_data.arn]
  }
}

resource "aws_iam_role_policy" "daily_details_sfn" {
  name   = "invoke"
  role   = aws_iam_role.daily_details_sfn.id
  policy = data.aws_iam_policy_document.daily_details_sfn.json
}

# Express 실행 로그 전달 — AWS 제약으로 Resource "*" (Global Constraints 의 예외)
data "aws_iam_policy_document" "sfn_log_delivery" {
  statement {
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "daily_details_sfn_logs" {
  name   = "log-delivery"
  role   = aws_iam_role.daily_details_sfn.id
  policy = data.aws_iam_policy_document.sfn_log_delivery.json
}

resource "aws_sfn_state_machine" "daily_details" {
  name     = "readerboard-daily-details"
  type     = "EXPRESS"
  role_arn = aws_iam_role.daily_details_sfn.arn

  # 잘못된 JSON 이면 jsondecode 가 plan 을 멈춘다
  definition = jsonencode(jsondecode(templatefile("${path.module}/../../crawler/daily-details.asl.json", {
    get_novel_data_function_arn = module.daily_get_novel_data.arn
  })))

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.daily_details.arn}:*"
    include_execution_data = true
    level                  = "ALL"
  }

  # 만들 때 로그 전달 권한을 확인한다
  depends_on = [aws_iam_role_policy.daily_details_sfn_logs, aws_iam_role_policy.daily_details_sfn]
}

# 데일리 Standard — 잠금 → purge → 65초 대기 → 랭킹 → Express(.sync) → consolidate (로직은 crawler/daily.asl.json 그대로)
resource "aws_iam_role" "daily_sfn" {
  name                 = "readerboard-daily-sfn"
  assume_role_policy   = data.aws_iam_policy_document.states_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "daily_sfn" {
  # GetRanking · ConsolidateAndSaveData(함수 ARN 직접), NotifyDuplicateRun · NotifyRecovered(lambda:invoke)
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.daily_get_ranking.arn, module.daily_get_ranking_browser.arn, module.daily_consolidate.arn, module.notify.arn]
  }

  # AcquireRunLock: RUN_LOCK#<date>
  statement {
    actions   = ["dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.daily_ranks_table}"]
  }

  # PurgeQueue (aws-sdk:sqs:purgeQueue)
  statement {
    actions   = ["sqs:PurgeQueue"]
    resources = [aws_sqs_queue.daily_details.arn]
  }

  # CallExpressWorkflowForParallelProcessing: states:startExecution.sync:2
  statement {
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.daily_details.arn]
  }

  statement {
    actions   = ["states:DescribeExecution", "states:StopExecution"]
    resources = ["arn:aws:states:${local.region}:${local.acct}:execution:${aws_sfn_state_machine.daily_details.name}:*"]
  }

  # .sync 가 쓰는 Step Functions 관리형 규칙(Terraform 이 만들지 않는다 — Global Constraints)
  statement {
    actions   = ["events:PutTargets", "events:PutRule", "events:DescribeRule"]
    resources = ["arn:aws:events:${local.region}:${local.acct}:rule/StepFunctionsGetEventsForStepFunctionsExecutionRule"]
  }
}

resource "aws_iam_role_policy" "daily_sfn" {
  name   = "pipeline"
  role   = aws_iam_role.daily_sfn.id
  policy = data.aws_iam_policy_document.daily_sfn.json
}

resource "aws_sfn_state_machine" "daily" {
  name     = "readerboard-daily"
  type     = "STANDARD"
  role_arn = aws_iam_role.daily_sfn.arn

  definition = jsonencode(jsondecode(templatefile("${path.module}/../../crawler/daily.asl.json", {
    daily_ranks_table                = local.daily_ranks_table
    notify_function_arn              = module.notify.arn
    details_queue_url                = aws_sqs_queue.daily_details.url
    get_ranking_function_arn         = module.daily_get_ranking.arn
    get_ranking_browser_function_arn = module.daily_get_ranking_browser.arn
    consolidate_function_arn         = module.daily_consolidate.arn
    daily_details_state_machine_arn  = aws_sfn_state_machine.daily_details.arn
  })))

  depends_on = [aws_iam_role_policy.daily_sfn]
}

# ---------------------------------------------------------------- 스케줄 (live 에서만 켠다)

resource "aws_iam_role" "daily_scheduler" {
  name                 = "readerboard-daily-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.scheduler_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "daily_scheduler" {
  statement {
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.daily.arn]
  }

  # 스케줄러는 DLQ 에도 실행 역할로 보낸다
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.daily_schedule_dlq.arn]
  }
}

resource "aws_iam_role_policy" "daily_scheduler" {
  name   = "start"
  role   = aws_iam_role.daily_scheduler.id
  policy = data.aws_iam_policy_document.daily_scheduler.json
}

# 옛 run-np-trend-crawler-daily 와 같은 시각 · 입력 · 재시도 · DLQ (입력은 2026-12-09 get-schedule 로 확인)
resource "aws_scheduler_schedule" "daily" {
  name                         = "daily"
  group_name                   = aws_scheduler_schedule_group.readerboard.name
  schedule_expression          = "cron(00 21 * * ? *)"
  schedule_expression_timezone = "Asia/Seoul"
  state                        = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_sfn_state_machine.daily.arn
    role_arn = aws_iam_role.daily_scheduler.arn
    input    = jsonencode({ target_novel_count = 500, scheduled = true })

    retry_policy {
      maximum_event_age_in_seconds = 900
      maximum_retry_attempts       = 185
    }

    dead_letter_config {
      arn = aws_sqs_queue.daily_schedule_dlq.arn
    }
  }
}

# ---------------------------------------------------------------- 알람 (→ readerboard-alerts, Discord 는 Task 7 의 접두 규칙)

# 성공 부재는 데이터 없음 = 위반이라 live 전에는 곧바로 ALARM 이 된다. actions_enabled 는 이메일만 막고 상태 변경 이벤트
# (→ readerboard-alarm-state → Discord 멘션)는 막지 못해서, live 전에는 데이터 없음을 위반으로 보지 않는다.
resource "aws_cloudwatch_metric_alarm" "daily_no_success" {
  alarm_name          = "readerboard-daily-no-success-26h"
  alarm_description   = "Readerboard 데일리(readerboard-daily)가 26시간 동안 한 번도 성공하지 않음(스케줄 미실행 포함)"
  namespace           = "AWS/States"
  metric_name         = "ExecutionsSucceeded"
  dimensions          = { StateMachineArn = aws_sfn_state_machine.daily.arn }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 26
  datapoints_to_alarm = 26
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  actions_enabled     = true
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# 스케줄이 꺼진 동안 DLQ 는 비어 있어 live 전에 울릴 일이 없다
resource "aws_cloudwatch_metric_alarm" "daily_schedule_dlq" {
  alarm_name          = "readerboard-daily-schedule-dlq"
  alarm_description   = "데일리 스케줄이 readerboard-daily 를 시작하지 못함 — 큐 readerboard-daily-schedule-dlq"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.daily_schedule_dlq.name }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}

# 실제 오류에만 울린다(데이터 없음 = 정상).
resource "aws_cloudwatch_metric_alarm" "daily_ingest_errors" {
  alarm_name          = "readerboard-daily-ingest-errors"
  alarm_description   = "데일리 적재 Lambda(readerboard-daily-ingest) 오류 — S3 {date}.jsonl → DynamoDB 적재가 실패하면 S3 가 2번 다시 부른 뒤 버린다. 로그 /aws/lambda/readerboard-daily-ingest"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = module.daily_ingest.function_name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}
