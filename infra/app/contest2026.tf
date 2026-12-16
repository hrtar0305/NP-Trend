# 2026 공모전 파이프라인(Distributed Map 판) — 3단계에서 옛 것 옆에 새로 만든다.
# 설정은 인벤토리 §1 · §5 · §7 · §8 과 옛 `contests/2026/deploy.sh`(2026-12-16 삭제, git 기록) 그대로, 이름만 새것. 상태 머신 권한은 그 인라인 정책 범위(버킷만 새것).

locals {
  contest_2026_bucket = "readerboard-contest-2026-${local.acct}"
  contest_2026_table  = "readerboard-contest-2026"
  contest_2026_sm     = "readerboard-contest-2026"
  # 파서가 원본을 쓰는 접두(RAW_HTML_PREFIX/CONTEST_YEAR) — ReprocessMap 도 여기서 목록을 읽는다
  contest_2026_raw_prefix = "contest/2026"
}

# ---------------------------------------------------------------- ID 수집기

data "aws_iam_policy_document" "contest_2026_id_collector" {
  source_policy_documents = [data.aws_iam_policy_document.kms_via_ssm.json]

  # 데일리가 쓴 로그인 쿠키(공개 전 작품 확인용)
  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["${local.ssm_arn}${local.auth_cookie_param}"]
  }

  # _get · _put: contest_novel_ids_2026.json · state/* · authors/*
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}/*"]
  }

  # _get 이 없는 키를 NoSuchKey 로 받으려면 목록 권한이 있어야 한다(없으면 403 이라 예외로 끝난다)
  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}"]
  }
}

module "contest_2026_id_collector" {
  source = "../modules/lambda"

  name               = "readerboard-contest-2026-id-collector"
  package            = var.packages["contest-2026-id-collector"]
  handler            = "app.handler"
  architecture       = "x86_64"
  timeout            = 900
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.contest_2026_id_collector.json
  log_retention_days = 365

  environment = {
    S3_BUCKET_NAME    = local.contest_2026_bucket
    CONTEST_YEAR      = "2026"
    START_ID          = "455000"
    CONTEST_FIRST_ID  = "455325"
    AUTH_COOKIE_PARAM = local.auth_cookie_param
  }
}

# 준비 실행(스케줄러 비동기 호출)이 시간 초과 뒤 자정 실행과 겹쳐 같은 상태 파일을 쓰지 않게 재시도를 끈다(deploy.sh 와 같음)
resource "aws_lambda_function_event_invoke_config" "contest_2026_id_collector" {
  function_name          = module.contest_2026_id_collector.function_name
  maximum_retry_attempts = 0
}

# ---------------------------------------------------------------- 날짜 · 시도 시작 (옛 fanout — ResolveDate · StartAttempt)

data "aws_iam_policy_document" "contest_2026_resolve_date" {
  # _record_attempt · _previous_attempt_errors: runs/{date}/{exec}/attempts/ · attempt-errors/ 목록 · 읽기 · 쓰기
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}/runs/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}"]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["runs/*"]
    }
  }
}

# 환경 변수 없음 — 마감은 코드 기본값, 상태 버킷은 상태 머신이 넘긴다(deploy.sh 와 같음)
module "contest_2026_resolve_date" {
  source = "../modules/lambda"

  name               = "readerboard-contest-2026-resolve-date"
  package            = var.packages["contest-2026-resolve-date"]
  handler            = "app.get_id_list_from_s3"
  architecture       = "x86_64"
  timeout            = 120
  memory_size        = 256
  policy_json        = data.aws_iam_policy_document.contest_2026_resolve_date.json
  log_retention_days = 365
}

# ---------------------------------------------------------------- 파서 (DMap 묶음 · 원본 재계산 · 연재 기록, 익명 세션)

data "aws_iam_policy_document" "contest_2026_parser" {
  # _upload_raw_batch: contest/2026/{date}/… (받기 · 재계산), episode-history/contest2026/{date}/… (연재 기록)
  statement {
    actions = ["s3:PutObject"]
    resources = [
      "arn:aws:s3:::${local.raw_bucket}/${local.contest_2026_raw_prefix}/*",
      "arn:aws:s3:::${local.raw_bucket}/episode-history/contest2026/*",
    ]
  }

  # reprocess_index · reparse_raw_batch: 그 날짜 원본 묶음 목록 · 읽기
  statement {
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${local.raw_bucket}/${local.contest_2026_raw_prefix}/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.raw_bucket}"]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.contest_2026_raw_prefix}/*"]
    }
  }

  # _midnight_reference · reprocess_index: 상태 버킷 runs/{date}/ 목록 · expected.json 읽기 · reprocess-index.json 쓰기
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}/runs/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}"]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["runs/*"]
    }
  }

  # _attach_history → episode_history.update_record: get_item · 조건부 put_item
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.episode_history_table}"]
  }

  # update_record(checks=): 바뀌지 않은 밤의 확인 표지(R4)
  statement {
    actions   = ["dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.episode_checks_table}"]
  }
}

module "contest_2026_parser" {
  source = "../modules/lambda"

  name         = "readerboard-contest-2026-parser"
  package      = var.packages["contest-2026-parser"]
  handler      = "parser.parse_dmap_batch"
  architecture = "x86_64"
  # EXPRESS 자식 한도(5분)보다 짧게 — 파서는 시간 예산 안에서 끝낸다(deploy.sh)
  timeout            = 290
  memory_size        = 512
  policy_json        = data.aws_iam_policy_document.contest_2026_parser.json
  log_retention_days = 365

  environment = {
    TZ                    = "Asia/Seoul" # Dockerfile 이 두던 값
    RAW_HTML_BUCKET       = local.raw_bucket
    RAW_HTML_PREFIX       = "contest"
    CONTEST_YEAR          = "2026"
    CONTEST_TABLE         = local.contest_2026_table
    EPISODE_HISTORY_TABLE = local.episode_history_table
  }
}

# ---------------------------------------------------------------- 대조 · 적재

data "aws_iam_policy_document" "contest_2026_consolidate" {
  # _get_json · _put_json(runs/ · state/), _dmap_rows(dmap-results/ manifest · 결과), 목록 파일
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}/*"]
  }

  # _get_json 이 없는 키를 NoSuchKey 로 받으려면 목록 권한이 있어야 한다
  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}"]
  }

  # 행 batch_writer · STATS put_item · CONTEST_AVAILABLE_DATES get_item/update_item · DateViewIndex query
  statement {
    actions = ["dynamodb:BatchWriteItem", "dynamodb:PutItem", "dynamodb:GetItem", "dynamodb:UpdateItem", "dynamodb:Query"]
    resources = [
      "${local.ddb_table_arn}/${local.contest_2026_table}",
      "${local.ddb_table_arn}/${local.contest_2026_table}/index/DateViewIndex",
    ]
  }
}

module "contest_2026_consolidate" {
  source = "../modules/lambda"

  name               = "readerboard-contest-2026-consolidate"
  package            = var.packages["contest-2026-consolidate"]
  handler            = "consolidate_contest_data.handler_dmap"
  architecture       = "x86_64"
  timeout            = 600
  memory_size        = 512
  policy_json        = data.aws_iam_policy_document.contest_2026_consolidate.json
  log_retention_days = 365

  environment = {
    DYNAMODB_TABLE_NAME = local.contest_2026_table
    STATE_BUCKET        = local.contest_2026_bucket
  }
}

# ---------------------------------------------------------------- 상태 머신

resource "aws_iam_role" "contest_2026_sfn" {
  name                 = "readerboard-contest-2026-sfn"
  assume_role_policy   = data.aws_iam_policy_document.states_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "contest_2026_sfn" {
  # ResolveDate · StartAttempt · DiscoverIds · Reconcile · Consolidate · ReprocessIndex(ARN 직접), ParseBatch · ReparseBatch ·
  # HistoryBatch · NotifyDuplicateRun · NotifyDegraded(lambda:invoke)
  statement {
    actions = ["lambda:InvokeFunction"]
    resources = [
      module.contest_2026_resolve_date.arn,
      module.contest_2026_id_collector.arn,
      module.contest_2026_parser.arn,
      module.contest_2026_consolidate.arn,
      module.notify.arn,
    ]
  }

  # AcquireRunLock: RUN_LOCK#<date> (deploy.sh RunLock)
  statement {
    actions   = ["dynamodb:PutItem"]
    resources = ["${local.ddb_table_arn}/${local.contest_2026_table}"]
  }

  # ItemReader(getObject) · ResultWriter(dmap-results/ · history-results/, 멀티파트) · RecordAttemptError (deploy.sh DMapS3)
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:ListMultipartUploadParts", "s3:AbortMultipartUpload"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.contest_2026_bucket}"]
  }

  # ReprocessMap ItemReader(listObjectsV2) — 2026 공모전 원본 접두로만 (deploy.sh RawRead)
  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.raw_bucket}"]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.contest_2026_raw_prefix}/*"]
    }
  }

  statement {
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${local.raw_bucket}/${local.contest_2026_raw_prefix}/*"]
  }

  # Distributed Map 자식(EXPRESS) 실행 — 자기 자신을 이름으로 가리킨다(ARN 을 참조하면 순환)
  statement {
    actions   = ["states:StartExecution"]
    resources = ["${local.state_machine_arn}:${local.contest_2026_sm}"]
  }

  statement {
    actions   = ["states:DescribeExecution", "states:StopExecution"]
    resources = ["arn:aws:states:${local.region}:${local.acct}:execution:${local.contest_2026_sm}/*"]
  }
}

resource "aws_iam_role_policy" "contest_2026_sfn" {
  name   = "pipeline"
  role   = aws_iam_role.contest_2026_sfn.id
  policy = data.aws_iam_policy_document.contest_2026_sfn.json
}

resource "aws_sfn_state_machine" "contest_2026" {
  name     = local.contest_2026_sm
  type     = "STANDARD"
  role_arn = aws_iam_role.contest_2026_sfn.arn

  definition = jsonencode(jsondecode(templatefile("${path.module}/../../contests/2026/contest_detail_parser/contest-2026.asl.json", {
    contest_2026_table                = local.contest_2026_table
    contest_2026_bucket               = local.contest_2026_bucket
    notify_function_arn               = module.notify.arn
    contest_resolve_date_function_arn = module.contest_2026_resolve_date.arn
    contest_id_collector_function_arn = module.contest_2026_id_collector.arn
    contest_parser_function_arn       = module.contest_2026_parser.arn
    contest_consolidate_function_arn  = module.contest_2026_consolidate.arn
  })))

  depends_on = [aws_iam_role_policy.contest_2026_sfn]
}

# ---------------------------------------------------------------- 스케줄

resource "aws_iam_role" "contest_2026_scheduler" {
  name                 = "readerboard-contest-2026-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.scheduler_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "contest_2026_scheduler" {
  statement {
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.contest_2026.arn]
  }

  # 준비 실행은 수집기를 직접 부른다
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [module.contest_2026_id_collector.arn]
  }
}

resource "aws_iam_role_policy" "contest_2026_scheduler" {
  name   = "start"
  role   = aws_iam_role.contest_2026_scheduler.id
  policy = data.aws_iam_policy_document.contest_2026_scheduler.json
}

# 옛 NovelFlowContest2026Daily 와 같다: 시작 요청 재시도는 30분 안(받기 마감과 같음), 예선 마감 뒤라 번호 훑기 없음. 종료일 없음(사람이 끈다).
resource "aws_scheduler_schedule" "contest_2026_daily" {
  name                         = "contest-2026-daily"
  group_name                   = aws_scheduler_schedule_group.readerboard.name
  schedule_expression          = "cron(0 0 * * ? *)"
  schedule_expression_timezone = "Asia/Seoul"
  state                        = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_sfn_state_machine.contest_2026.arn
    role_arn = aws_iam_role.contest_2026_scheduler.arn
    input    = jsonencode({ skip_discovery = true })

    retry_policy {
      maximum_event_age_in_seconds = 1800
      maximum_retry_attempts       = 185
    }
  }
}

# 옛 NovelFlowContest2026Prep — 예선 마감 뒤라 할 일이 없어 단계와 무관하게 꺼 둔다(정의만 남겨 다시 켤 수 있게, 결정 2026-10-30)
resource "aws_scheduler_schedule" "contest_2026_prep" {
  name                         = "contest-2026-prep"
  group_name                   = aws_scheduler_schedule_group.readerboard.name
  schedule_expression          = "cron(30 11,23 * * ? *)"
  schedule_expression_timezone = "Asia/Seoul"
  state                        = "DISABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = module.contest_2026_id_collector.arn
    role_arn = aws_iam_role.contest_2026_scheduler.arn
    # jsonencode 는 < > 를 \u003c \u003e 로 바꿔 Scheduler 의 컨텍스트 치환이 깨지므로 리터럴로 쓴다
    input = "{\"mode\":\"prep\",\"execution_id\":\"prep-<aws.scheduler.scheduled-time>\"}"

    retry_policy {
      maximum_retry_attempts = 0
    }
  }
}

# ---------------------------------------------------------------- 알람

# daily.tf 의 daily_no_success 와 같이 데이터 없음 = 위반(breaching)
resource "aws_cloudwatch_metric_alarm" "contest_2026_no_success" {
  alarm_name          = "readerboard-contest-2026-no-success-26h"
  alarm_description   = "2026 공모전 자정 수집(readerboard-contest-2026)이 26시간 동안 한 번도 성공하지 않음(스케줄 미실행 포함)"
  namespace           = "AWS/States"
  metric_name         = "ExecutionsSucceeded"
  dimensions          = { StateMachineArn = aws_sfn_state_machine.contest_2026.arn }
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

resource "aws_cloudwatch_metric_alarm" "contest_2026_collector_errors" {
  alarm_name          = "readerboard-contest-2026-collector-errors"
  alarm_description   = "2026 공모전 ID 수집기(준비 실행 11:30·23:30 / 자정) Lambda 오류 — 로그 /aws/lambda/readerboard-contest-2026-id-collector"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = module.contest_2026_id_collector.function_name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}
