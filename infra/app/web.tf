import {
  to = aws_api_gateway_rest_api.web
  id = "33jdh3age1"
}

import {
  to = aws_api_gateway_resource.proxy
  id = "33jdh3age1/sjeh3x"
}

import {
  to = aws_api_gateway_method.root_get
  id = "33jdh3age1/ti4hnwvwch/GET"
}

import {
  to = aws_api_gateway_method.proxy_any
  id = "33jdh3age1/sjeh3x/ANY"
}

import {
  to = aws_api_gateway_integration.root_get
  id = "33jdh3age1/ti4hnwvwch/GET"
}

import {
  to = aws_api_gateway_integration.proxy_any
  id = "33jdh3age1/sjeh3x/ANY"
}

import {
  to = aws_api_gateway_stage.prod
  id = "33jdh3age1/prod"
}

import {
  to = aws_api_gateway_method_settings.prod_all
  id = "33jdh3age1/prod/*/*"
}

import {
  to = aws_api_gateway_usage_plan.web
  id = "0gtgam"
}

import {
  to = aws_api_gateway_usage_plan.warmer
  id = "1kpnm5"
}

import {
  to = aws_api_gateway_api_key.web
  id = "v9fi49kgbi"
}

import {
  to = aws_api_gateway_api_key.warmer
  id = "earps6xf41"
}

import {
  to = aws_api_gateway_usage_plan_key.web
  id = "0gtgam/v9fi49kgbi"
}

import {
  to = aws_api_gateway_usage_plan_key.warmer
  id = "1kpnm5/earps6xf41"
}

import {
  to = aws_cloudfront_distribution.web
  id = "E1PP4QRS4HH998"
}

import {
  to       = aws_wafv2_web_acl.web
  provider = aws.us_east_1
  id       = "835ae555-a984-456e-a585-816308ffcd20/novelflow-web-plan/CLOUDFRONT"
}

# 2단계: 웹 API Gateway · CloudFront · WAF 는 운영 중인 것을 가져왔다(Task 8). 가져온 뒤에도 import 블록은 남긴다(CI plan 에 가져오기가 보이게).
# Task 10b 에서 새 함수 readerboard-web-api · 새 버킷 · 새 Function · 새 OAC 로 옮기고 이름을 readerboard 로 바꿨다(WAF 이름만 예외).
# 관리하지 않는 것(2026-12-16 retire_legacy.py 로 지움): 옛 함수 np-trend-webapp-api · 옛 워머와 그 스케줄, 옛 버킷, 옛 CloudFront Function · OAC,
# GET / 의 메서드 · 통합 응답(AWS_PROXY 라 쓰이지 않음), 옛 배포 273ocx 등 배포 이력.

locals {
  # AWS 관리형 캐시 · 오리진 요청 정책(모든 계정에서 같은 ID)
  cf_managed_caching_optimized  = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  cf_managed_cors_custom_origin = "59781a5b-3903-41f3-afcb-af62929ccde1"
  cf_origin_s3                  = "web-bucket"
  cf_origin_api                 = "33jdh3age1.execute-api.ap-northeast-2.amazonaws.com"
}

# ---------------------------------------------------------------- API Gateway (REST)

resource "aws_api_gateway_rest_api" "web" {
  name = "readerboard-web-api"

  endpoint_configuration {
    types = ["REGIONAL"]
  }
}

resource "aws_api_gateway_resource" "proxy" {
  rest_api_id = aws_api_gateway_rest_api.web.id
  parent_id   = aws_api_gateway_rest_api.web.root_resource_id
  path_part   = "{proxy+}"
}

resource "aws_api_gateway_method" "root_get" {
  rest_api_id      = aws_api_gateway_rest_api.web.id
  resource_id      = aws_api_gateway_rest_api.web.root_resource_id
  http_method      = "GET"
  authorization    = "NONE"
  api_key_required = true
}

resource "aws_api_gateway_method" "proxy_any" {
  rest_api_id      = aws_api_gateway_rest_api.web.id
  resource_id      = aws_api_gateway_resource.proxy.id
  http_method      = "ANY"
  authorization    = "NONE"
  api_key_required = true

  request_parameters = {
    "method.request.path.proxy" = true
  }
}

resource "aws_api_gateway_integration" "root_get" {
  rest_api_id             = aws_api_gateway_rest_api.web.id
  resource_id             = aws_api_gateway_method.root_get.resource_id
  http_method             = aws_api_gateway_method.root_get.http_method
  type                    = "AWS_PROXY"
  integration_http_method = "POST"
  uri                     = module.web_api.invoke_arn
  content_handling        = "CONVERT_TO_TEXT"
}

resource "aws_api_gateway_integration" "proxy_any" {
  rest_api_id             = aws_api_gateway_rest_api.web.id
  resource_id             = aws_api_gateway_method.proxy_any.resource_id
  http_method             = aws_api_gateway_method.proxy_any.http_method
  type                    = "AWS_PROXY"
  integration_http_method = "POST"
  uri                     = module.web_api.invoke_arn
  content_handling        = "CONVERT_TO_TEXT"

  request_parameters = {
    "integration.request.path.proxy" = "method.request.path.proxy"
  }
}

# 배포는 가져오지 않고 새로 둔다: 메서드 · 통합 정의가 바뀌면 새 배포가 먼저 생기고 스테이지가 옮겨 간다.
resource "aws_api_gateway_deployment" "web" {
  rest_api_id = aws_api_gateway_rest_api.web.id

  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_resource.proxy,
      aws_api_gateway_method.root_get,
      aws_api_gateway_method.proxy_any,
      aws_api_gateway_integration.root_get,
      aws_api_gateway_integration.proxy_any,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "prod" {
  rest_api_id   = aws_api_gateway_rest_api.web.id
  stage_name    = "prod"
  deployment_id = aws_api_gateway_deployment.web.id
}

# 스테이지 기본 스로틀(burst 20 · rate 10). 사용량 계획의 스로틀과 따로 걸린다.
resource "aws_api_gateway_method_settings" "prod_all" {
  rest_api_id = aws_api_gateway_rest_api.web.id
  stage_name  = aws_api_gateway_stage.prod.stage_name
  method_path = "*/*"

  settings {
    throttling_burst_limit = 20
    throttling_rate_limit  = 10
  }
}

# ---------------------------------------------------------------- 키 · 사용량 계획

# 키 값은 AWS 가 만든 그대로(설정에 두지 않음). CloudFront 오리진 헤더가 web 키 값을, 워머가 SSM 에 옮긴 warmer 키 값을 쓴다.
# name 은 그 자리에서 바뀐다(교체되면 값이 새로 생겨 둘 다 끊긴다 — 이름을 바꿀 때 plan 이 update 인지 볼 것).
resource "aws_api_gateway_api_key" "web" {
  name = "readerboard-web"
  # provider 기본값("Managed by Terraform")을 막고 지금처럼 빈 설명으로 둔다.
  description = ""

  lifecycle {
    prevent_destroy = true # 교체 · 삭제는 키 값이 새로 생기거나(키) Free 요금제가 떨어지는(WAF · 배포) 사고다 — plan 에서 막는다
  }
}

resource "aws_api_gateway_api_key" "warmer" {
  name = "readerboard-warmer"
  # provider 기본값("Managed by Terraform")을 막고 지금처럼 빈 설명으로 둔다.
  description = ""

  lifecycle {
    prevent_destroy = true # 교체 · 삭제는 키 값이 새로 생기거나(키) Free 요금제가 떨어지는(WAF · 배포) 사고다 — plan 에서 막는다
  }
}

resource "aws_api_gateway_usage_plan" "web" {
  name = "readerboard-web"

  api_stages {
    api_id = aws_api_gateway_rest_api.web.id
    stage  = aws_api_gateway_stage.prod.stage_name
  }

  quota_settings {
    limit  = 10000
    period = "MONTH"
  }

  throttle_settings {
    burst_limit = 20
    rate_limit  = 10
  }
}

resource "aws_api_gateway_usage_plan" "warmer" {
  name = "readerboard-warmer"

  api_stages {
    api_id = aws_api_gateway_rest_api.web.id
    stage  = aws_api_gateway_stage.prod.stage_name
  }

  quota_settings {
    limit  = 300
    period = "DAY"
  }

  throttle_settings {
    burst_limit = 1
    rate_limit  = 1
  }
}

resource "aws_api_gateway_usage_plan_key" "web" {
  usage_plan_id = aws_api_gateway_usage_plan.web.id
  key_id        = aws_api_gateway_api_key.web.id
  key_type      = "API_KEY"
}

resource "aws_api_gateway_usage_plan_key" "warmer" {
  usage_plan_id = aws_api_gateway_usage_plan.warmer.id
  key_id        = aws_api_gateway_api_key.warmer.id
  key_type      = "API_KEY"
}

# ---------------------------------------------------------------- WAF (us-east-1, CloudFront Free 요금제에 딸림)

# 이름은 끝까지 그대로(Task 4b 결정 1 — 바꾸려면 Free 요금제를 해지했다 다시 가입해야 한다).
# 태그 밖의 값(설명 · 규칙 등)을 바꾸면 provider 가 UpdateWebACL 을 설정 전체로 부르는데, provider 6.75 는 이 ACL 의
# OnSourceDDoSProtectionConfig 를 몰라 그 요청에서 빠진다 — 그래서 설명도 빈 값 그대로(DECISIONS 2026-12-09).
# 태그만 바꾸면 TagResource 만 불린다. us_east_1 별칭에는 default_tags 가 없어 태그를 여기 적는다.
resource "aws_wafv2_web_acl" "web" {
  provider = aws.us_east_1

  name  = "novelflow-web-plan"
  scope = "CLOUDFRONT"

  tags = {
    Project   = "Readerboard"
    ManagedBy = "terraform"
  }

  default_action {
    allow {}
  }

  rule {
    name     = "per-ip-rate"
    priority = 0

    action {
      block {}
    }

    statement {
      rate_based_statement {
        aggregate_key_type    = "IP"
        evaluation_window_sec = 300
        limit                 = 1000
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "novelflow-per-ip-rate"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "novelflow-web-plan"
    sampled_requests_enabled   = true
  }

  lifecycle {
    prevent_destroy = true # 교체 · 삭제는 키 값이 새로 생기거나(키) Free 요금제가 떨어지는(WAF · 배포) 사고다 — plan 에서 막는다
  }
}

# ---------------------------------------------------------------- CloudFront

resource "aws_cloudfront_distribution" "web" {
  enabled             = true
  is_ipv6_enabled     = true
  http_version        = "http2"
  price_class         = "PriceClass_All"
  default_root_object = "index.html"
  web_acl_id          = aws_wafv2_web_acl.web.arn
  comment             = "Readerboard web"

  tags = {
    Name = "readerboard-web"
  }

  # 새 버킷(data 스택)은 이름 규칙으로 가리킨다. 버킷 정책(아래 aws_s3_bucket_policy.web)은 Task 10a 에서 먼저 걸어 두었다 —
  # 그 정책이 이 배포의 ARN 을 참조하므로 depends_on 을 걸면 순환이 된다.
  origin {
    origin_id                = local.cf_origin_s3
    domain_name              = "${local.web_bucket}.s3.${local.region}.amazonaws.com"
    origin_access_control_id = aws_cloudfront_origin_access_control.web.id
  }

  origin {
    origin_id   = local.cf_origin_api
    domain_name = "${aws_api_gateway_rest_api.web.id}.execute-api.${local.region}.amazonaws.com"
    origin_path = "/${aws_api_gateway_stage.prod.stage_name}"

    custom_header {
      name  = "x-api-key"
      value = aws_api_gateway_api_key.web.value
    }

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id       = local.cf_origin_s3
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true
    cache_policy_id        = local.cf_managed_caching_optimized

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa_rewrite.arn
    }
  }

  ordered_cache_behavior {
    path_pattern             = "/api/*"
    target_origin_id         = local.cf_origin_api
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = local.cf_managed_caching_optimized
    origin_request_policy_id = local.cf_managed_cors_custom_origin
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }

  lifecycle {
    prevent_destroy = true # 교체 · 삭제는 키 값이 새로 생기거나(키) Free 요금제가 떨어지는(WAF · 배포) 사고다 — plan 에서 막는다
  }
}

# ================================================================ 새 웹 리소스 (Task 10a 에서 만들고 10b 에서 위 리소스를 이쪽으로 돌림)

# 사람이 넣는 String(JSON 객체 {변수 이름: "id,id,..."}). 키(변수 이름)는 비밀이 아니고 값만 가린다 —
# value 는 통째로 sensitive 라 그대로 풀면 환경 변수 전체(테이블 이름까지)가 plan 에서 가려진다 — 그래서 insecure_value 로 풀고
# 값마다 sensitive() 로 감싼다(notify.tf 의 DISCORD_MENTION_USER_ID 와 같은 효과).
data "aws_ssm_parameter" "award_ids" {
  name = "/readerboard/web/award-ids"
}

locals {
  web_tables = {
    DAILY_TABLE           = "readerboard-daily-ranks"
    CONTEST_TABLE_2025    = "readerboard-contest-2025"
    CONTEST_TABLE_2026    = "readerboard-contest-2026"
    EPISODE_HISTORY_TABLE = "readerboard-episode-history"
    EPISODE_CHECKS_TABLE  = "readerboard-episode-checks"
  }

  award_ids = { for k, v in jsondecode(data.aws_ssm_parameter.award_ids.insecure_value) : k => sensitive(v) }

  web_bucket       = "readerboard-web-${local.acct}"
  warmer_key_param = "/readerboard/web/warmer-key"
  ddb_table_arn    = "arn:aws:dynamodb:${local.region}:${local.acct}:table"
}

# ---------------------------------------------------------------- 웹 API Lambda

data "aws_iam_policy_document" "web_api" {
  statement {
    actions = ["dynamodb:GetItem", "dynamodb:Query", "dynamodb:BatchGetItem", "dynamodb:Scan"]
    resources = flatten([
      for t in distinct(values(local.web_tables)) : [
        "${local.ddb_table_arn}/${t}",
        "${local.ddb_table_arn}/${t}/index/*",
      ]
    ])
  }
}

module "web_api" {
  source = "../modules/lambda"

  name               = "readerboard-web-api"
  package            = var.packages["web-api"]
  handler            = "api.main.handler"
  architecture       = "arm64"
  timeout            = 30
  memory_size        = 2048
  policy_json        = data.aws_iam_policy_document.web_api.json
  log_retention_days = 30

  environment = merge(local.web_tables, local.award_ids, {
    # 성인작 제외 장치(CLAUDE.md 「변경 전 반드시 확인」 — 2026-12-06 부터 운영에서 켬)
    HIDE_ADULT_CONTENT = "true"
  })
}

# 이게 없으면 통합이 가리키는 이 함수를 API Gateway 가 부르지 못해 API 전체가 500 이다.
resource "aws_lambda_permission" "web_api" {
  statement_id  = "apigateway"
  action        = "lambda:InvokeFunction"
  function_name = module.web_api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.web.execution_arn}/*/*"
}

# ---------------------------------------------------------------- 워머

data "aws_iam_policy_document" "web_warmer" {
  statement {
    actions   = ["ssm:GetParameter"]
    resources = ["${local.ssm_arn}${local.warmer_key_param}"]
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

module "web_warmer" {
  source = "../modules/lambda"

  name               = "readerboard-web-warmer"
  package            = var.packages["web-warmer"]
  handler            = "lambda_warmer.lambda_handler"
  architecture       = "arm64"
  timeout            = 30
  memory_size        = 128
  policy_json        = data.aws_iam_policy_document.web_warmer.json
  log_retention_days = 30

  environment = {
    # 옛 워머와 같은 GET / (스테이지 주소 + /). 키는 readerboard-warmer 계획의 워머 키.
    API_ENDPOINT  = "${aws_api_gateway_stage.prod.invoke_url}/"
    API_KEY_PARAM = local.warmer_key_param
  }
}

resource "aws_iam_role" "web_warmer_scheduler" {
  name                 = "readerboard-web-warmer-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.scheduler_assume.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "web_warmer_scheduler" {
  name = "invoke"
  role = aws_iam_role.web_warmer_scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = module.web_warmer.arn
    }]
  })
}

# 옛 워머 스케줄(NP-Trend-Warmer-Schedule)은 이 스케줄을 켠 apply 직후 손으로 끈다 — 둘이 함께 돌면
# readerboard-warmer 계획(일 300건)을 나눠 써 약 1시간 뒤부터 429 가 난다(옛 것만으로 하루 288건).
# 재시도 0 은 옛 스케줄과 같다(놓친 핑은 5분 뒤 다음 핑이 대신한다).
resource "aws_scheduler_schedule" "web_warmer" {
  name                = "web-warmer"
  group_name          = aws_scheduler_schedule_group.readerboard.name
  schedule_expression = "rate(5 minutes)"
  state               = "ENABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = module.web_warmer.arn
    role_arn = aws_iam_role.web_warmer_scheduler.arn
    input    = "{}"

    retry_policy {
      maximum_retry_attempts = 0
    }
  }
}

# ---------------------------------------------------------------- 프론트 (CloudFront Function · OAC · 버킷 정책)

# 코드는 옛 novelflow-spa-rewrite(LIVE)를 그대로 받은 것.
resource "aws_cloudfront_function" "spa_rewrite" {
  name    = "readerboard-spa-rewrite"
  runtime = "cloudfront-js-2.0"
  comment = "SPA routing: extensionless paths -> /index.html"
  publish = true
  code    = file("${path.module}/spa-rewrite.js")
}

resource "aws_cloudfront_origin_access_control" "web" {
  name                              = "readerboard-web"
  description                       = "Readerboard frontend bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# 버킷(data 스택)은 이름 규칙으로 가리킨다. 배포가 새 OAC 로 이 버킷을 읽는다.
data "aws_iam_policy_document" "web_bucket" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${local.web_bucket}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.web.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "web" {
  bucket = local.web_bucket
  policy = data.aws_iam_policy_document.web_bucket.json
}

# make web(scripts/deploy_web.sh)이 무효화에 쓴다. 버킷 이름은 data 스택 출력 web_bucket.
output "web_distribution_id" {
  value = aws_cloudfront_distribution.web.id
}
