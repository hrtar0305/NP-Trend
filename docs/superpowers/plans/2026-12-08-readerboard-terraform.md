# Readerboard 2단계 Terraform 이전 구현 계획

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 이 프로젝트의 AWS 리소스를 `readerboard` 이름으로 Terraform 이 정의하게 옮기고, 수집을 하루도 놓치지 않은 채 옛 리소스를 지운다.

**Architecture:** 스택 셋(`bootstrap` · `data` · `app`)을 S3 상태 하나에 키로 나눠 둔다. 이름을 바꿀 수 없는 리소스는 새 이름으로 옆에 만들고 수집이 없는 시간에 전환하며, CloudFront · API Gateway · WAF 만 가져온다(API Gateway 는 이름을 고치고, 이름 필드가 없는 CloudFront 와 Free 요금제에 딸린 WAF `novelflow-web-plan` 은 설명 · 태그만 고친다). 배포는 "PR(CI 가 plan 요약을 댓글로) → 머지 → 사용자가 `make apply`" 한 길이다.

**Tech Stack:** Terraform(AWS provider 6.x), Python 3.13(빌드 · 이전 · 요약 스크립트, unittest), GitHub Actions + OIDC, AWS CLI.

**Spec:** `docs/superpowers/specs/2026-12-08-readerboard-terraform-design.md` (이 계획은 설계의 절 이름을 그대로 쓴다. 설계와 이 계획이 다르면 이 계획의 「설계와 달라진 점」이 우선한다.)

## Global Constraints

- 리전 `ap-northeast-2`. CloudFront 용 WAF 만 provider 별칭 `aws.us_east_1`.
- 이름은 설계 「이름 규칙」 표 그대로. 버킷 끝의 계정 ID 는 `data.aws_caller_identity` 로만 — **코드 · 문서 · 로그에 계정 ID 를 쓰지 않는다**(공개 리포).
- provider `default_tags`: `Project = "Readerboard"`, `ManagedBy = "terraform"`.
- Terraform 은 설치한 판을 `required_version`(정확한 판) · CI `setup-terraform` 에 같은 값으로 고정하고 `.terraform.lock.hcl` 을 커밋한다. AWS provider `~> 6.0`.
- 상태: 버킷 `readerboard-tfstate-<acct>`, 키 `bootstrap/terraform.tfstate` · `data/terraform.tfstate` · `app/terraform.tfstate`, `use_lockfile = true`. 버킷 이름은 `-backend-config` 로 넘긴다(코드에 계정 ID 없음).
- 비밀값(SecureString)은 Terraform 리소스로 만들지도 데이터 소스로 읽지도 않는다. Lambda 환경 변수에는 매개변수 **이름**만 둔다.
- 사람이 넣는 SSM String(이메일 · 멘션 대상 · 수상작 ID)은 데이터 소스로 읽고 `sensitive()` 로 감싼다.
- Lambda 로그 그룹은 Terraform 이 함수보다 먼저 만든다. 보존(Task 4b 결정 3): 수집 · 적재 · 알림 쪽(데일리 Lambda 3 · 적재 · 검색 동기화 · 2026 공모전 Lambda 4 · 알림 · 사용량 감시)은 **365일**, 웹 API · 워머 · Express 상태 머신 실행 로그는 **30일**. 옛 로그 그룹은 4단계에서 지우지 않고 365일 보존을 건다.
- IAM: 구성 요소별 역할, 리소스는 `readerboard-*` 이름으로 좁힌다. `*FullAccess` 관리형 정책 금지. 전환 기간에만 옛 리소스 이름을 허용하고 4단계에서 뺀다. 예외: Express 상태 머신 로그 전달 액션(`logs:CreateLogDelivery` · `GetLogDelivery` · `UpdateLogDelivery` · `DeleteLogDelivery` · `ListLogDeliveries` · `PutResourcePolicy` · `DescribeResourcePolicies` · `DescribeLogGroups`)은 AWS 제약으로 `Resource = "*"`.
- `app` 스택은 `data` 스택 리소스(버킷 · ECR · 테이블)를 데이터 소스로 조회하지 않고 이름 규칙으로 조합한다. 유일한 예외는 데일리 테이블 스트림 ARN(`pipeline_stage != "built"` 일 때만). 그래야 `data` 를 바꾸는 같은 PR 의 `app` plan 이 CI 에서 깨지지 않는다.
- `data` 스택의 모든 리소스에 `lifecycle { prevent_destroy = true }`. 테이블은 PITR · 삭제 방지 켬.
- 시험에 운영 API(CloudFront · API Gateway 경유) 사용량을 쓰지 않는다 — 새 API Lambda 는 `aws lambda invoke` 로 직접 확인한다. 브라우저 확인은 전환 직후 화면 한두 번만.
- 수집 시간대(20:55~21:20, 23:55~01:00 KST)에는 `apply` · 전환을 하지 않는다. `kei-health-*` 리소스는 건드리지 않는다.
- Step Functions 관리형 규칙 `StepFunctionsGetEventsForStepFunctionsExecutionRule` 은 Terraform 으로 만들거나 가져오지 않고 정리 대상에도 넣지 않는다(새 데일리 상태 머신의 `.sync` 가 계속 쓴다).
- 비밀값을 출력하는 명령(`get-function-configuration` 의 `Environment`, `get-parameter --with-decryption`, `get-distribution-config` 의 오리진 헤더)을 그대로 실행하지 않는다 — `--query` 로 이름만 뽑거나 값을 가린다.
- 커밋 · PR 은 CLAUDE.md 「Git」 규칙(짧은 브랜치, 본문 구조, 리뷰 봇 3개 결과 확인 뒤 에이전트 머지). `apply` 는 머지 뒤 사용자가 하거나, 사용자가 지켜보는 자리에서 승인받고 에이전트가 한다.

## 설계와 달라진 점 (계획하며 정한 것)

0. **백엔드 환경 변수 기본값은 옛 테이블 이름으로 둔다**(`NovelRanks` · `ContestStats2025` · `NovelFlowContest2026` · `NovelFlowEpisodeHistory`): 옛 Lambda 가 전환 전까지 계속 동작해야 하고, 새 Lambda 는 Terraform 환경 변수로 `readerboard-*` 를 받는다. 기본값은 Task 17 에서 새 이름으로 바꾼다.

1. **수상작 ID 는 매개변수 하나**: `/readerboard/web/award-ids`(String, JSON 객체 `{변수 이름: 값}`). SSM 은 빈 문자열을 못 담아서 변수마다 매개변수를 두면 빈 변수에서 데이터 소스가 깨진다. 4KB 를 넘으면 복사 스크립트가 멈춘다.
2. **ECR 수명 주기는 최신 2개**: 이미지를 푸시한 뒤 `apply` 가 실패하거나 미뤄지면, 최신 1개 규칙이 지금 Lambda 가 쓰는 이미지를 지워 그날 밤 수집이 깨질 수 있다. 같은 저장소의 이미지는 계층을 나눠 써서 추가 비용이 거의 없다.
3. **옛 알림 규칙의 대상을 바꾸지 않는다**: 새 규칙 `readerboard-pipeline-failure` · `readerboard-alarm-state` 의 패턴에 새 이름 접두(`readerboard-`)와 옛 이름 목록을 함께 넣고, 새 규칙이 확인되면 옛 규칙 두 개를 끈다. 관리하지 않는 옛 리소스를 고치지 않아도 된다.
4. **첫 실행 실패 때 날짜 복사 스크립트를 만들지 않는다**: 옛 파이프라인이 그날을 살리면 그 날짜의 파일(데일리 `{date}.jsonl` · 원본 묶음)을 옛 버킷에서 새 버킷으로 복사한다. 데일리는 S3 알림이 새 테이블에 적재하고, 공모전은 원본과 그날 실행 상태(`runs/<날짜>/`)를 복사한 뒤 새 상태 머신 `reprocess` 로 다시 계산한다. 연재 기록은 다음 실행이 마지막 확인일부터 이어 받는다.
5. **파이프라인 연결 단계는 변수 하나**: `infra/app/terraform.tfvars` 의 `pipeline_stage = "built" | "rehearsal" | "live"`. 값을 바꾸는 것도 PR 이다(아래 Task 13).
6. **DynamoDB 내보내기는 임시 버킷** `readerboard-migration-<acct>`(스크립트가 만들고 4단계에서 지움). 새 버킷에 두면 전환일의 `sync --delete` 가 지운다. 같은 이유로 원본 버킷의 `archive/` 는 전환일 동기화에서 뺀다.
7. **일회성 비용 추정을 고친다**: 서울 단가와, 가져오기가 압축을 푼 `DYNAMODB_JSON` 크기로 과금되는 점, 이전 전 백업 · 옛 테이블 PITR 기간을 넣으면 설계의 "약 $0.5"가 아니라 약 $1.5 다(아래 「비용 확인」). 3단계 전에 그달 지출을 사용량 감시 보고로 확인한다.
8. **리허설에서 못 타는 경로는 IAM 시뮬레이션으로 확인한다**: 공모전 자정 실행의 날짜 잠금 · 받기(ParseMap) · 연재 기록(HistoryMap)은 오후에 실제로 돌릴 수 없다(늦은 실행 거절). 그 경로의 권한은 `aws iam simulate-principal-policy` 로 확인하고, 스케줄러 역할은 한 번만 도는 `at()` 스케줄로 실제 시작을 확인한다.

## Review Focus

- **관계없는 PR 의 plan 이 "변경 없음"이어야 한다**: 테스트 파일 · `__pycache__` · 문서만 바뀐 PR 에서 Lambda 가 "변경"으로 나오면 plan 댓글이 무의미해진다 → Task 3 `test_hash_ignores_tests_and_cache`.
- **plan 요약 · CI 로그에 값이 새지 않아야 한다**: 실패한 plan, 민감 값이 든 plan JSON 에서도 주소와 동작만 나와야 한다 → Task 4 `test_summary_never_contains_values`.
- **포크 PR · 비밀 없음**: OIDC 토큰이 없는 PR 에서 plan job 은 실패가 아니라 건너뛰어야 한다(실패하면 CI 가 빨개지고 리뷰 봇이 돌지 않는다) → Task 4 Step 6.
- **이전 스크립트를 두 번 돌리거나 대상이 이미 있을 때**: 덮어쓰지 않고, 값을 출력하지 않아야 한다. 리허설 사본 지우기는 운영 테이블을 절대 지우지 못해야 한다 → Task 6 `test_existing_target_not_overwritten`, Task 14 `test_drop_refuses_untagged_or_protected`.
- **S3 알림 · 스트림이 대량 복사보다 먼저 달리면** 과거 전체가 다시 적재된다 → Task 13 Step 2(`pipeline_stage = "built"` plan 에 알림 · ESM 이 없어야 함).
- **SSM 에서 비밀을 못 읽으면 조용히 넘어가지 않는다**: 알림 Lambda 가 웹훅을 못 읽고 성공으로 끝나면 알림이 사라진다 → Task 5 `test_webhook_read_failure_raises`.
- **4KB 넘는 인증 쿠키**: 크롤러는 `Tier='Intelligent-Tiering'` 으로 쓴다. 복사가 Standard 로 쓰면 큰 쿠키에서 실패한다 → Task 6 `test_cookie_tier_preserved`.

---

## 파일 구조

```
infra/
  Makefile                 init/plan/apply/build/web 명령 하나씩 (계정 ID 는 실행 때 조회)
  bootstrap/main.tf        상태 버킷 · OIDC 공급자 · CI plan 역할
  data/main.tf             버킷 4 · ECR 2 · (전환일부터) 테이블 4
  app/
    main.tf                provider · backend · 공통 데이터 소스 · locals(이름)
    notify.tf              SNS · 알림 Lambda · 규칙 2 · 사용량 감시 · 예산 · 스케줄 그룹
    web.tf                 API Gateway · CloudFront · WAF · 웹 API · 워머 · OAC · Function · 프론트 버킷 정책
    daily.tf               데일리 Lambda 3 · 상태 머신 2 · 큐 · 적재 · 검색 동기화 · 알람 · 스케줄
    contest2026.tf         공모전 Lambda 4 · 상태 머신 · 스케줄 2 · 알람 2
    terraform.tfvars       pipeline_stage
  modules/lambda/          함수 + 역할 + 로그 그룹 + 인라인 정책
  scripts/
    build.py               입력 해시 · zip · 이미지 (tfvars JSON 출력)
    plan_summary.py        plan JSON → PR 댓글 마크다운
    copy_params.py         옛 SSM · 환경 변수 → 새 SSM (값 출력 안 함)
    migrate_tables.py      PITR · 백업 · 내보내기 · 가져오기 · 개수 비교 · 리허설 사본 지우기
    retire_legacy.py       옛 리소스 목록(dry-run 기본) · 지우기
    test_*.py, requirements.txt
.github/workflows/terraform.yml
crawler/daily.asl.json, crawler/daily-details.asl.json            (이름 변경 + 템플릿 변수)
contests/2026/contest_detail_parser/contest-2026.asl.json         (이름 변경 + 템플릿 변수)
```

`.gitignore` 에 `infra/build/`, `infra/**/.terraform/`, `*.tfplan`, `infra/**/generated*.tf` 추가.

## PR · 단계 지도

| 단계 | PR | Task | apply |
|---|---|---|---|
| 0 | `chore/terraform-bootstrap` | 1, 2, 3, 4, 4b | bootstrap |
| 1 | `feat/terraform-notify` | 5, 6, 7 | app (+ 테스트 리소스 정리) |
| 2 | `chore/terraform-web-import` | 8 | app (가져오기만, 변경 0) |
| 2 | `feat/terraform-web-new` | 9, 10a | data → web 배포 → app (새 것 생성, 전환 없음) |
| 2 | `feat/terraform-web-switch` | 10b | app (API · CloudFront 전환, 이름 변경) |
| 3 | `feat/terraform-pipeline` | 11, 12, 13, 14 | data → build → app (`built`) |
| 3 | `chore/pipeline-rehearsal` · `chore/pipeline-live` | 15, 16 | app (`rehearsal` → `live`) |
| 3 | `docs/terraform-operations` | 17 | 없음 |
| 4 | `chore/retire-legacy` | 18 | 정리 스크립트 |

---

## 0단계 — 기반

### Task 1: 먼저 확인할 위험 4가지 (읽기 전용)

**Files:**
- Modify: `docs/superpowers/specs/2026-12-08-readerboard-terraform-design.md` (「먼저 확인할 위험」 아래에 `### 확인 결과 (날짜)` 추가)
- Create: `docs/superpowers/specs/2026-12-08-aws-inventory.md` (세션 조사 기록에서 옮김 — 사용자 · 이메일 · 계정 ID 없는지 확인)

**Interfaces:**
- Produces: 결과 넷 — (1) WAF 를 새 ACL 로 바꿔 달 수 있음/없음, (2) 상태 머신 정의 차이 목록, (3) `ContestStats2025` 가져오기 예상 시간, (4) 이름 변경 뒤 키 유지 여부. Task 8 · 9 · 11 · 15 가 이 결과를 따른다.

- [ ] **Step 1: 인벤토리를 리포로 옮기고 민감 정보가 없는지 확인**

Run: `grep -nE '[0-9]{12}|@|NP-Trend\b.*Administrator' docs/superpowers/specs/2026-12-08-aws-inventory.md`
Expected: 출력 없음(IAM 사용자 절은 "관리자 사용자 1명(이름 변경 예정)" 한 줄로 줄인다).

- [ ] **Step 2: 위험 1 — CloudFront Free 요금제와 WAF**

`aws cloudfront get-distribution --id E1PP4QRS4HH998 --query 'Distribution.DistributionConfig.{waf:WebACLId,origins:Origins.Items[].DomainName}'`(헤더 값이 안 나오게 이 query 만 쓴다)와 AWS 문서(CloudFront flat-rate pricing plans — web ACL 교체 · 배포 설정 변경 시 요금제 유지 조건)를 확인한다. 문서가 교체를 허용한다고 명시하지 않으면 "교체 불가 — `novelflow-web-plan` 을 이름 그대로 가져옴"으로 기록한다. 요금제에 딸리지 않은 web ACL 은 표준 요금(ACL 월 $5 + 규칙 월 $1)이라 예산을 넘긴다 — 교체한다면 Task 10b 확인 직후 옛 ACL 을 바로 지운다(4단계까지 두지 않음).

- [ ] **Step 3: 위험 2 — 상태 머신 정의 차이**

배포본을 `aws stepfunctions describe-state-machine --query definition` 으로 받아 리포 JSON(자리표시자를 실제 값으로 바꾼 것)과 `jq -S` 정렬 후 `diff` 한다(스크래치패드에서, 계정 ID 가 든 파일은 리포에 두지 않음). 대상: `NpTrendCrawlerWorkflow` ↔ `crawler/NovelFlowCrawlerWorkflow.json`, `NpTrendCrawlerExpressWorkflow` ↔ `crawler/NovelFlowCrawlerExpressWorkflow.json`, `NovelFlowContest2026DMapWorkflow` ↔ 2026 JSON.
Expected: 자리표시자 외 차이 0. 차이가 있으면 배포본 기준으로 리포를 맞추는 PR(`fix/sfn-definition-drift`)을 먼저 낸다.

- [ ] **Step 4: 위험 3 — 가져오기 시간**

AWS 문서의 ImportTable 처리 속도와 `ContestStats2025`(686MB, GSI 1개) 크기로 예상 시간을 적는다. 이 테이블은 쓰기가 없어 Task 15 「미리」에서 옮기므로 창 제약은 나머지 3개(합 약 0.5GB)에만 걸린다.

- [ ] **Step 5: 위험 4 — API Gateway 이름 변경**

AWS 문서(UpdateRestApi · UpdateUsagePlan · UpdateApiKey 의 `/name` patch)로 ID · 키 값 · 계획 연결이 유지되는지 확인해 적는다.

- [ ] **Step 6: Commit** (`docs: Terraform 이전 전 위험 확인 결과와 AWS 인벤토리를 남긴다`)

### Task 2: bootstrap 스택

**Files:**
- Create: `infra/bootstrap/main.tf`, `infra/data/main.tf` · `infra/app/main.tf`(뼈대: `terraform`(판 고정 · `backend "s3"`) · `provider` · `default_tags` 만 — CI plan job 이 첫 PR 부터 두 스택을 돌릴 수 있게), `infra/Makefile`, `.gitignore` 항목
- Modify: `docs/DECISIONS.md` (새 항목 「인프라를 Terraform 으로 정의한다」 — 설계의 접근 방법 · 설계와 달라진 점 요약)

**Interfaces:**
- Produces: 상태 버킷 `readerboard-tfstate-<acct>`, OIDC 공급자 `token.actions.githubusercontent.com`, 역할 `readerboard-ci-plan`(출력 `ci_plan_role_arn`). Makefile 타깃 `init STACK=`, `plan STACK=`, `apply STACK=`, `build`, `web`.

- [ ] **Step 1: 상태 버킷** — 버전 관리 켬, SSE-S3, 공개 차단 4종, 버킷 정책으로 TLS 아닌 요청 거부, 이전 버전 90일 뒤 만료.
- [ ] **Step 2: CI plan 역할**
  - 신뢰: `token.actions.githubusercontent.com:aud = sts.amazonaws.com`, `:sub = repo:hrtar0305@62719570/Readerboard@1010517103:pull_request`(이것 하나; 이 저장소는 불변 sub 형식이라 소유자 · 저장소 ID 가 들어간다 — `gh api repos/hrtar0305/Readerboard/actions/oidc/customization/sub` 로 확인).
  - 허용: 관리형 `ReadOnlyAccess` + 상태 버킷 `s3:GetObject`(`arn:aws:s3:::readerboard-tfstate-<acct>/*`) · `s3:ListBucket`.
  - 명시적 거부(인라인) — 계정 전체(옛 리소스 · `kei-health-*` 포함)의 데이터를 막는다:
    - `s3:GetObject*`, NotResource = `arn:aws:s3:::readerboard-tfstate-<acct>/*`(객체 ARN — 버킷 ARN 만 쓰면 상태 읽기까지 막힌다).
    - `lambda:GetFunction`, `lambda:GetFunctionConfiguration`, NotResource = `arn:aws:lambda:*:<acct>:function:readerboard-*` — 옛 Lambda 환경 변수의 평문 비밀(웹훅 · Algolia 쓰기 키 · 워머 키)이 4단계까지 남아 있다.
    - `ssm:GetParameter*`, NotResource = String 세 개(`/readerboard/alerts/email`, `/readerboard/discord/mention-user-id`, `/readerboard/web/award-ids`).
    - `dynamodb:GetItem`/`BatchGetItem`/`Query`/`Scan`/`GetRecords`/`GetShardIterator`, `sqs:ReceiveMessage`, `logs:GetLogEvents`/`FilterLogEvents`/`StartQuery`/`GetQueryResults`, `states:GetExecutionHistory`/`DescribeExecution`, `kms:Decrypt`, `secretsmanager:GetSecretValue`, `ecr:BatchGetImage`/`GetDownloadUrlForLayer` — 모든 리소스.
  - 세션 최대 1시간.
- [ ] **Step 3: Makefile** — `ACCOUNT := $(shell aws sts get-caller-identity --query Account --output text)`; `init` 은 `terraform -chdir=$(STACK) init -backend-config=bucket=readerboard-tfstate-$(ACCOUNT)`; `plan`/`apply` 는 `app` 일 때 `-var-file=../build/packages.tfvars.json` 를 붙인다; `apply STACK=app` 은 `zips`(`build.py zips`)에만 의존한다. 이미지는 따로 `make images`(ECR 이 생기는 3단계부터). `ci-plan STACK=` 은 `plan` 과 같은 인자에 `-lock=false -input=false -out=tfplan` — CI 가 이 타깃만 부른다(인자가 갈라지지 않게).
- [ ] **Step 4: 로컬 상태로 만들고 S3 로 옮기기** (사용자 승인 뒤)

Run: `terraform -chdir=infra/bootstrap init && terraform -chdir=infra/bootstrap apply` → backend 블록 추가 → `make init STACK=bootstrap` 에 `-migrate-state`.
Expected: `aws s3 ls s3://readerboard-tfstate-<acct>/bootstrap/` 에 상태 파일, 로컬 `terraform.tfstate` 삭제됨.

- [ ] **Step 5: GitHub 비밀 등록** — `terraform -chdir=infra/bootstrap output -raw ci_plan_role_arn | gh secret set AWS_PLAN_ROLE_ARN`(ARN 이 화면에 찍히지 않게 파이프로. 역할 ARN 은 계정 ID 를 담으므로 변수가 아니라 비밀).
- [ ] **Step 6: Commit**

### Task 3: 빌드 스크립트 (입력 해시 · zip · 이미지)

**Files:**
- Create: `infra/scripts/build.py`, `infra/scripts/test_build.py`, `infra/scripts/requirements.txt`(`boto3` 고정판)
- Modify: `.github/workflows/ci.yml` (python matrix 에 `dir: infra/scripts, req: requirements.txt, start: .`)

**Interfaces:**
- Produces:
  - `input_hash(paths: list[Path], extra: str = "") -> str` — 파일 경로(리포 기준 상대) + 내용의 sha256, 정렬 순서 고정. `test_*.py`, `__pycache__/`, `*.pyc` 는 넣지 않는다. `extra` 는 의존성 판 · 플랫폼 문자열.
  - `PACKAGES: dict[str, Package]` — 함수 키 → 소스 파일 목록 · requirements 파일 · pip 플랫폼(`manylinux2014_x86_64` 또는 `manylinux2014_aarch64`). 키: `daily-consolidate`(consolidate_data.py, raw_store.py, `zstandard==0.23.0`), `daily-ingest`(data_ingestion.py, tag_stats.py), `search-sync`(update_search_index.py + data-pipeline/requirements.txt), `web-api`(webapp/backend/api/*.py + requirements.lambda.txt, aarch64), `web-warmer`(lambda_warmer.py), `notify`(discord_notify.py), `usage-watch`(usage_watch.py), `contest-2026-id-collector`(app.py + requirements), `contest-2026-resolve-date`(contest_detail_parser/app.py), `contest-2026-consolidate`(consolidate_contest_data.py).
  - `IMAGES: dict[str, Path]` — `crawler` → `crawler/`, `contest-2026-parser` → `contests/2026/contest_detail_parser/`. 해시 대상은 그 폴더의 `git ls-files` 결과(테스트 제외).
  - Terraform 은 이 해시를 `aws_lambda_function.source_code_hash` 에 넣는다. provider 문서: "synthetic argument tracked only by the AWS provider and does not need to match the hashing algorithm used by Lambda to compute the `CodeSha256`" — 입력 해시여도 영구 diff 가 생기지 않는다(Task 7 Step 3b 에서 실측).
  - CLI: `build.py hashes` → `infra/build/packages.tfvars.json` = `{"packages": {키: {"zip": 경로, "hash": 해시}}, "images": {키: 태그}}`(태그 = 해시 앞 16자). `build.py zips` → 위 파일 + zip. `build.py images` → 태그가 ECR 에 없을 때만 `docker buildx build --platform linux/amd64 --provenance=false --sbom=false --output type=image,oci-mediatypes=false,push=true`. 빌드 대상 폴더에 커밋 안 된 변경이 있으면 `--allow-dirty` 없이는 멈춘다.

- [ ] **Step 1: 실패하는 테스트**

```python
def test_hash_stable_and_order_independent(self):      # 같은 파일 다른 순서 → 같은 해시
def test_hash_changes_with_content_or_extra(self):     # 내용 한 글자 · extra 판 바뀌면 다른 해시
def test_hash_ignores_tests_and_cache(self):           # test_x.py · __pycache__/x.pyc 추가해도 같은 해시
def test_tfvars_shape(self):                           # hashes 출력에 PACKAGES 의 모든 키와 IMAGES 의 모든 키
```

- [ ] **Step 2:** `cd infra/scripts && python -m unittest test_build -v` → FAIL(모듈 없음)
- [ ] **Step 3:** `build.py` 구현. zip 은 파일 mtime 을 고정(1980-01-01)하고 이름순으로 넣는다(해시가 입력 기준이라 필수는 아니지만 같은 입력이면 같은 zip).
- [ ] **Step 4:** 테스트 PASS, `python infra/scripts/build.py hashes` 두 번 → `packages.tfvars.json` 동일(`sha256sum`).
- [ ] **Step 5: Commit**

### Task 4: CI plan job 과 PR 댓글 요약

**Files:**
- Create: `.github/workflows/terraform.yml`, `infra/scripts/plan_summary.py`, `infra/scripts/test_plan_summary.py`

**Interfaces:**
- Consumes: Task 2 비밀 `AWS_PLAN_ROLE_ARN`, Task 3 `build.py hashes`.
- Produces: `summarize(plan: dict, stack: str) -> str` — `resource_changes[]` 중 `mode == "managed"` 이고 동작이 `no-op` 가 아니거나 `change.importing` 이 있는 것만, `address` 와 동작(생성 · 변경 · 교체 · 삭제 · 가져오기)만 쓴다. 맨 위 줄은 개수, 교체 · 삭제가 있으면 그 위에 `**주의: 교체 · 삭제 N건**`. 변경이 없으면 `변경 없음`.

- [ ] **Step 1: 실패하는 테스트**

```python
def test_counts_and_addresses(self):           # create 2 · update 1 → "생성 2 · 변경 1", 주소 3개
def test_replace_and_delete_flagged_first(self):  # ["delete","create"] → 교체, 첫 줄 "**주의: 교체 · 삭제 1건**"
def test_import_listed(self):                  # no-op + importing → "가져오기"
def test_no_changes(self):                     # → "변경 없음"
def test_summary_never_contains_values(self):  # before/after 에 "SECRET-VALUE" 를 넣어도 출력에 없음
```

- [ ] **Step 2:** FAIL 확인 → **Step 3:** 구현 → **Step 4:** PASS
- [ ] **Step 5: 워크플로**
  - `on: pull_request`, job `plan`(matrix `stack: [data, app]`), `permissions: {contents: read, id-token: write, pull-requests: write}`.
  - `if: github.event.pull_request.head.repo.full_name == github.repository`.
  - `hashicorp/setup-terraform` 에 `terraform_wrapper: false`(래퍼가 stdout 을 출력값으로 남기지 않게).
  - `aws-actions/configure-aws-credentials` 로 역할 가정(계정 ID 가림 기본값 유지).
  - `python infra/scripts/build.py hashes` → `make init` → `make ci-plan STACK=<stack> > /dev/null 2> plan.err`(읽기 전용 역할은 잠금 파일을 쓸 수 없어 `-lock=false`). 실패하면 `grep '^Error:' plan.err` 의 요약 줄만 로그에 남기고 실패로 끝낸다(진단 본문은 설정 · 값 조각을 담을 수 있다 — 자세한 원인은 로컬 `make plan`). 성공하면 `terraform show -json tfplan | python infra/scripts/plan_summary.py <stack> > summary.md`.
  - 댓글: 요약 첫 줄에 `<!-- tf-plan:<stack> -->` 를 넣고, `gh api repos/{owner}/{repo}/issues/<PR>/comments` 에서 같은 표지가 든 이전 댓글이 있으면 PATCH, 없으면 POST(스택 둘이 댓글 하나를 서로 덮지 않게).
  - plan 파일 · JSON 은 아티팩트로 올리지 않는다.
- [ ] **Step 6: 포크 · 비밀 없음 확인** — `act` 없이 확인하기 어렵다. `if` 조건이 job 수준에 있는지 리뷰하고, 첫 PR 에서 job 이 실행 · 댓글 2개(data · app)가 달리는지 본다.
- [ ] **Step 7:** zip 없이 plan 이 되는지 — app 스택에 zip Lambda 가 처음 생기는 Task 7 PR 에서 CI plan 이 성공하는지 본다. 실패하면 CI 에서 `build.py zips` 를 돌린다(이미지 빌드는 하지 않는다).
- [ ] **Step 8: Commit** → PR `chore/terraform-bootstrap`(Task 1~4b) → 머지 → 이미 apply 된 bootstrap 확인.

### Task 4b: 사용자 결정 반영과 E2E 체크리스트 (2026-12-08 추가)

0단계 코드가 끝난 뒤 사용자가 정한 것(2026-12-08):

1. **WAF `novelflow-web-plan` 은 이름 그대로 둔다**(유일한 이름 예외 확정). 바꿔 달려면 Free 요금제를 해지(즉시)했다 다시 가입해야 하는데, 재가입이 보장되지 않는다(계정당 Free 3개 · 해지분 포함 여부 문서에 없음 · "과거 사용량이 자격에 영향" 문장). 설명(description) · 태그만 readerboard 로.
2. **CloudFront 배포는 그대로**(이름 필드 없음, 도메인은 README · 백엔드 CORS 에 쓰임). 설명(comment) · 태그만 readerboard 로.
3. **로그 보존**: 수집 · 적재 · 알림 쪽(데일리 Lambda 셋 · 적재 · 검색 동기화 · 2026 공모전 Lambda 넷 · 알림 · 사용량 감시)은 365일, 웹 API · 워머 · Express 상태 머신 실행 로그는 30일. 옛 로그 그룹은 4단계에서 지우지 않고 365일 보존을 걸어 자연히 사라지게 한다. 근거: 지금 25개 · 550MB · 저장비 월 약 2센트라 비용이 아니라 조사 필요 기간으로 정한다.
4. **테스트 리소스는 1단계에서 지운다**: `NovelRanksTest` · `ContestStatsTest`(코드 참조 없음 확인) · 테스트 버킷 2개를, 목록을 사용자에게 보인 뒤 지운다(4단계를 기다리지 않음). 시험은 dry-run 과 리허설로 대신한다.
5. **plan 리뷰에 새 봇을 두지 않는다**: 기존 봇 셋은 PR 댓글을 이미 읽는다. CLAUDE.md 리뷰 규칙에 "Terraform PR 은 plan 댓글의 목록이 PR 의도와 맞는지, data 스택 교체 · 삭제가 없는지"를, 머지 조건에 같은 확인을 더한다.
6. **그림자 운영은 하지 않는다**: 전환 뒤 새 파이프라인으로 돌리고, 그 결과가 옛 시스템에서 기대하던 형식 · 내용과 맞는지를 E2E 체크리스트로 따로 본다. 라이브 수집 값(조회수 등)은 초 단위로 변해 값 단위 비교는 하지 않는다 — 형식(필드 · 타입 · 개수)과, 값이 바뀔 수 없는 것(지난 날짜의 웹 API 응답)만 같아야 한다.

**Files:**
- Modify: 이 계획(Global Constraints 로그 보존 줄, PR 지도 0단계, Task 7 에 테스트 리소스 정리 단계, Task 8 · 10b 에 WAF · CloudFront 설명 · 태그, Task 15 · 16 에 E2E 확인, Task 18 옛 로그 그룹 처리), 설계(로그 보존 · WAF 문구 — 위 1 · 3), `docs/DECISIONS.md` 의 2026-12-08 Terraform 항목(위 1~6), `CLAUDE.md` Git 절(위 5).
- Create: `docs/superpowers/specs/2026-12-08-e2e-checklist.md`, `scripts/e2e_shape.py`, `scripts/test_e2e_shape.py`, 기준값 `docs/superpowers/specs/e2e-baseline/<수집 날짜>.json`.

**Interfaces:**
- `python scripts/e2e_shape.py snapshot --target old|mixed|new [--daily-date D] [--contest-date D] --out FILE`(`mixed` = 2단계: 테이블 · 버킷은 옛 이름, 웹 API 만 `readerboard-web-api`) — 읽기 전용으로 "모양"을 기록한다. 날짜를 주지 않으면 가장 최근에 끝난 날.
- `python scripts/e2e_shape.py compare BASE CURRENT` — 다르면 차이를 출력하고 exit 1.
- 기록 파일에는 **값을 넣지 않는다**: 필드 이름 · 타입 · 개수 · 특수 항목 존재 여부 · 지난 날짜 웹 응답 본문의 sha256 만. 계정 ID 는 `<acct>` 로 가린다.

- [ ] **Step 1: 결정 1~6 을 문서에 반영** — 위 Files 의 Modify 목록. DECISIONS 는 이 브랜치에서 새로 쓴 항목을 고친다(append-only 는 머지된 항목 기준).
- [ ] **Step 2: 실패하는 테스트**

```python
def test_shape_of_nested_json(self):        # {"a":1,"b":[{"c":"x"}]} → {"a":["int"],"b[]":["list"],"b[].c":["str"]} 꼴, 값 없음
def test_shape_merges_types_across_items(self):  # 항목마다 다른 타입은 합집합
def test_compare_reports_missing_extra_and_type_change(self):
def test_compare_past_date_hash_mismatch_fails(self):
def test_snapshot_never_contains_values(self):    # 입력에 "SECRET-VALUE" 를 넣어도 기록에 없음
```

- [ ] **Step 3:** FAIL → 구현 → PASS. 대상 이름은 `--target` 별 표 하나(old = 지금 배포 이름, new = 설계 「이름 규칙」 표). 보는 것:
  - 데일리: 그날 `{date}.jsonl` 줄 수와 줄의 모양, 원본 묶음 존재, 테이블의 그날 항목 수와 모양(날짜 인덱스 Query — 전체 Scan 금지), `STATS#` · `RSNAP#` · `RUN_LOCK#` 존재, `AVAILABLE_DATES` 에 그날 포함, 연재 기록 테이블에 그날 갱신.
  - 2026 공모전: 그날 항목 수와 모양, `DAILY_TAG_STATS#` · `TAG_STATS#` 존재, 상태 버킷 `runs/<날짜>/` 존재.
  - 웹: 웹 API Lambda 를 `aws lambda invoke`(API Gateway 이벤트 모양, GET 만)로 직접 불러 엔드포인트마다 상태 코드 · 응답 모양을 기록하고, **고정한 지난 날짜**의 응답은 본문 sha256 도 기록(데이터를 그대로 옮기므로 전환 뒤에도 같아야 한다). 운영 API(CloudFront · API Gateway) 사용량을 쓰지 않는다. 성인작 차단 목록이 다시 만들어지면 지난 날짜 응답도 바뀌므로 기준값을 다시 뜬다(체크리스트에 적음).
- [ ] **Step 4: 체크리스트** `2026-12-08-e2e-checklist.md` — 데일리 · 공모전 · 웹 · 알림/감시 · 보안 절마다 항목(무엇 · 어떻게 · 기대 · 언제). 언제 = 기준값(지금) · 각 단계 apply 뒤(해당 절) · 전환일 · 전환 뒤 7일 매일. 스크립트로 못 보는 것(실패 알림이 Discord 로 오는지, 늦은 재실행 거절, 키 없는 호출 403, 사용량 보고 도착)은 수동 확인 방법을 적는다.
- [ ] **Step 5: 기준값 기록** — 지금 운영(old)으로 `snapshot` 을 떠서 `e2e-baseline/` 에 커밋. 같은 날짜로 한 번 더 떠서 `compare` 가 차이 0 인지(스크립트 자체의 결정성) 확인.
- [ ] **Step 6: Commit**

---

## 1단계 — 알림 · 감시

### Task 5: 알림 Lambda · 사용량 감시 코드

**Files:**
- Modify: `utils/discord_notify.py`, `utils/usage_watch.py`
- Create: `utils/test_discord_notify.py`

**Interfaces:**
- Produces: 알림 Lambda 환경 변수 `DISCORD_WEBHOOK_PARAM`(매개변수 이름), `DISCORD_MENTION_USER_ID`, `CONTEST_2026_TABLE`(RUN_LOCK 안내 문구용). 함수 `webhook_url() -> str`(`functools.cache`, `WithDecryption=True`, 실패 시 예외 그대로).
- 상태 머신 표에 `readerboard-daily: ('데일리 랭킹', 0)`, `readerboard-contest-2026: ('2026 공모전', 12)` 추가(옛 키는 4단계까지 남김).
- 알람 표에 새 이름 5개: `readerboard-daily-no-success-26h`, `readerboard-daily-schedule-dlq`, `readerboard-daily-ingest-errors`, `readerboard-contest-2026-no-success-26h`, `readerboard-contest-2026-collector-errors`. 안내 문구의 스케줄 · 로그 그룹 · 큐 이름을 새 이름으로(옛 키는 옛 문구 그대로 남김).
- 봇 이름 `Readerboard`, User-Agent `Readerboard-Notify/2.0`, `usage_watch` User-Agent `readerboard-usage-watch/1`.
- `usage_watch.py` 의 기본값(`0gtgam` · `E1PP4QRS4HH998` · `NP-Trend-Monthly-Cost` · `/NovelFlow/...` · `novelflow-discord-notify`)을 지우고 `os.environ[...]` 필수로 — Terraform 이 채운다.

- [ ] **Step 1: 실패하는 테스트**

```python
def test_webhook_read_once_and_cached(self):    # 가짜 ssm.get_parameter 를 두 번 불러도 호출 1회, Name 은 환경 변수 값
def test_webhook_read_failure_raises(self):     # get_parameter 예외 → post() 가 예외(성공으로 끝나지 않음)
def test_new_state_machine_label(self):         # ...:stateMachine:readerboard-daily 실패 이벤트 → 제목에 '데일리 랭킹'
def test_new_alarm_names_known(self):           # 새 알람 5개 모두 ALARMS 에 있음
def test_legacy_names_still_known(self):        # NpTrendCrawlerWorkflow · novelflow-daily-no-success-26h 도 그대로
```

- [ ] **Step 2:** `cd utils && python -m unittest test_discord_notify -v` → FAIL
- [ ] **Step 3:** 구현 (boto3 클라이언트는 함수 안에서 만들어 테스트가 가짜로 바꿀 수 있게)
- [ ] **Step 4:** `python -m unittest discover -p 'test_*.py'` 전부 PASS(기존 `test_usage_watch` 포함 — 필수 환경 변수는 테스트에서 `setUpModule` 로 채운다)
- [ ] **Step 5: Commit**

### Task 6: SSM 복사 스크립트

**Files:**
- Create: `infra/scripts/copy_params.py`, `infra/scripts/test_copy_params.py`

**Interfaces:**
- Produces: `COPIES` 표(출처 → 대상 · 형식) —
  - SSM → SSM(SecureString 유지): `/NP-Trend/NOVELPIA_ID` → `/readerboard/novelpia/id`, `/NP-Trend/NOVELPIA_PASS` → `/readerboard/novelpia/password`, `/NP-Trend/AUTH_COOKIES` → `/readerboard/daily/auth-cookies`(형식 그대로, `Tier='Intelligent-Tiering'` — 크롤러가 쓰는 방식과 같게, 4KB 초과 대비), `/NovelFlow/ALGOLIA_USAGE_API_KEY` → `/readerboard/algolia/usage-key`.
  - Lambda 환경 변수 → SecureString: `novelflow-discord-notify:DISCORD_WEBHOOK_URL` → `/readerboard/discord/webhook-url`, `np-trend-algolia-updater:ALGOLIA_ADMIN_API_KEY` → `/readerboard/algolia/admin-key`, `np-trend-utils-lambda-warmer:API_KEY` → `/readerboard/web/warmer-key`.
  - → String: `novelflow-discord-notify:DISCORD_MENTION_USER_ID` → `/readerboard/discord/mention-user-id`; `np-trend-webapp-api` 의 `*_IDS_2025` · `*_IDS_2026` 전부 → `/readerboard/web/award-ids`(JSON); SNS `np-trend-crawler-failure-notifications` 의 이메일 구독 endpoint → `/readerboard/alerts/email`.
  - `run(ssm, lam, sns, only: set[str] | None, overwrite: bool, dry_run: bool) -> list[str]` — 대상 이름과 상태(`copied` · `exists` · `missing-source` · `dry-run`)만 담은 줄 목록. 값은 반환 · 출력하지 않는다.
  - CLI: `copy_params.py [--only NAME ...] [--overwrite] [--dry-run]`(기본은 dry-run 아님, `--dry-run` 먼저 돌린다).

- [ ] **Step 1: 실패하는 테스트**

```python
def test_dry_run_writes_nothing(self):             # 가짜 put_parameter 호출 0
def test_existing_target_not_overwritten(self):    # 대상 있음 → 'exists', put 0; --overwrite 면 put 1
def test_values_never_in_output(self):             # 반환 줄 · stdout(redirect_stdout) 어디에도 출처 값 없음
def test_award_ids_json_keeps_empty_vars(self):    # 빈 변수도 키로 남음, 4096 바이트 넘으면 SystemExit
def test_secure_types(self):                       # 웹훅 · 쓰기 키 · 워머 키는 SecureString, 이메일 · 멘션 · 수상작은 String
def test_cookie_tier_preserved(self):              # auth-cookies 의 put_parameter 에 Tier='Intelligent-Tiering'
```

- [ ] **Step 2~4:** FAIL → 구현 → PASS
- [ ] **Step 5: Commit**

### Task 7: app 스택 뼈대 · Lambda 모듈 · 알림 · 감시 · 예산

**Files:**
- Create: `infra/modules/lambda/{main.tf,variables.tf,outputs.tf}`, `infra/app/notify.tf`, `infra/app/terraform.tfvars`(`pipeline_stage = "built"`)
- Modify: `infra/app/main.tf`(Task 2 뼈대에 변수 · 공통 데이터 소스 · locals)

**Interfaces:**
- Consumes: Task 3 `var.packages` · `var.images`, Task 5 환경 변수 이름, Task 6 매개변수 이름.
- Produces: `module "lambda"` 입력 — `name`, `package`(`{zip, hash}`) 또는 `image_uri` + `image_command`, `handler`, `runtime = "python3.13"`, `architecture`, `timeout`, `memory_size`, `environment`(map), `policy_json`, `log_retention_days`(기본값 없음 — Global Constraints 대로 365 또는 30, 이 Task 의 알림 · 사용량 감시는 365); 출력 `function_name`, `arn`, `invoke_arn`, `role_name`. 함수 설명은 `package.hash`(또는 이미지 태그) 앞 12자. 역할에는 자기 로그 그룹 쓰기만 기본으로 붙인다.
- `locals.legacy_state_machines`(옛 상태 머신 이름 3개), `locals.legacy_alarms`(옛 알람 이름 5개) — 4단계에서 지운다.
- 출력: `notify_function_arn`, `alerts_topic_arn`, `schedule_group_name = "readerboard"`.

- [ ] **Step 1: 리소스**
  - SNS `readerboard-alerts` + 이메일 구독(`sensitive(data.aws_ssm_parameter.alert_email.value)`).
  - 알림 Lambda `readerboard-notify`(128MB · 10초, 역할은 `ssm:GetParameter` on 웹훅 · `kms:Decrypt` with `kms:ViaService = ssm.ap-northeast-2.amazonaws.com`).
  - 규칙 `readerboard-pipeline-failure`(`stateMachineArn` 에 `{"prefix": "arn:aws:states:<r>:<a>:stateMachine:readerboard-"}` + 옛 이름 ARN, 상태 FAILED · TIMED_OUT · ABORTED).
  - 규칙 `readerboard-alarm-state`(`resources` 에 `readerboard-` 알람 접두 + 옛 알람 ARN).
  - 두 규칙 → 알림 Lambda + `aws_lambda_permission`. `readerboard-pipeline-failure` 는 SNS `readerboard-alerts` 도 대상으로(지금 규칙처럼 이메일 기록), 토픽 정책에 `events.amazonaws.com` 의 `sns:Publish`(조건 `aws:SourceArn` = 이 규칙 ARN)와 알람용 `cloudwatch.amazonaws.com` 게시 허용.
  - 사용량 감시 `readerboard-usage-watch`(arm64 256MB 60초, 환경 변수: 계획 ID · 배포 ID · 예산 이름 · Algolia 앱 ID · 사용 키 매개변수 이름 · 알림 함수 이름, 역할은 지금 `novelflow-usage-watch-role` 의 권한을 문서로 확인해 같은 범위).
  - 스케줄 그룹 `readerboard`, 스케줄 `usage-watch`(지금 `novelflow-usage-watch` 와 같은 cron · 시간대).
  - 예산 `readerboard-monthly`(COST 월 5 USD, ACTUAL 80 · 100 · 400%, FORECASTED 80%, 구독자는 이메일 데이터 소스).
- [ ] **Step 2: 복사 실행** (사용자 승인 뒤) — `python infra/scripts/copy_params.py --dry-run` → 목록 확인 → `python infra/scripts/copy_params.py`. Expected: 모든 줄 `copied`.
- [ ] **Step 3:** `make plan STACK=app` → 생성만, 변경 · 삭제 0.
- [ ] **Step 3b:** apply 뒤 바로 `make plan STACK=app` → 변경 0(`source_code_hash` 영구 diff 없음 실측). diff 가 나오면 멈추고 Task 3 해시 방식을 다시 정한다.
- [ ] **Step 4: PR · 머지 · apply** — 사용자가 이메일 구독 확인.
- [ ] **Step 5: 확인**
  - `ALARM → OK` 가짜 알람 이벤트(`{"source":"aws.cloudwatch","detail-type":"CloudWatch Alarm State Change","time":"<지금>","detail":{"alarmName":"readerboard-test","state":{"value":"OK"},"previousState":{"value":"ALARM"}}}`)로 `aws lambda invoke --function-name readerboard-notify` → Discord 에 멘션 없는 한 건(`INSUFFICIENT_DATA → OK` 는 코드가 일부러 보내지 않으므로 SSM 읽기 · 전송을 검증하지 못한다).
  - `aws lambda invoke --function-name readerboard-usage-watch` → Discord 보고 한 건(새 예산은 계산값이 최대 하루 늦게 채워지므로 지출 칸은 다음 날 확인).
  - E2E 체크리스트 「알림 · 감시」 절(`docs/superpowers/specs/2026-12-08-e2e-checklist.md`).
- [ ] **Step 6: 옛 것 끄기** — `aws events disable-rule --name novelflow-pipeline-failure`, `... novelflow-alarm-state`, `aws scheduler update-schedule`(옛 `novelflow-usage-watch` 를 DISABLED 로, 다른 필드 그대로). 다음 날 새 사용량 보고의 지출이 옛 보고와 같은 것을 본 뒤 옛 예산 `NP-Trend-Monthly-Cost` 삭제.
- [ ] **Step 7: 테스트 리소스 지우기**(Task 4b 결정 4 — 4단계를 기다리지 않음) — 대상은 테이블 `NovelRanksTest` · `ContestStatsTest`, 버킷 `np-trend-data-test` · `novelflow-raw-html-test-<acct>-ap-northeast-2-an`. 먼저 `grep -rnE 'NovelRanksTest|ContestStatsTest|np-trend-data-test|raw-html-test' --exclude-dir=docs .` 가 출력 없음(코드 참조 없음, 2026-12-08 확인)과 네 개의 현재 상태(`describe-table` 항목 수 · 삭제 방지 꺼짐, 버킷 객체 수)를 사용자에게 보이고 승인받는다. 테이블은 백업 없이 `aws dynamodb delete-table`. 버킷은 버전 관리가 켜져 있어 `aws s3 rb --force` 로는 이전 버전이 남으므로 boto3 `s3.Bucket(name).object_versions.delete()` 뒤 `bucket.delete()`. 끝나면 네 이름의 `describe-table` · `head-bucket` 이 없음(NotFound). 시험은 dry-run 과 리허설(Task 15)로 대신한다.

---

## 2단계 — 웹

### Task 8: API Gateway · CloudFront · WAF 가져오기 (변경 0)

**Files:**
- Create: `infra/app/web.tf`

**Interfaces:**
- Produces: `aws_api_gateway_rest_api.web`(id `33jdh3age1`), `aws_api_gateway_stage.prod`, 사용량 계획 `web`(0gtgam) · `warmer`(1kpnm5), 키 `web` · `warmer` 와 계획 연결, `aws_cloudfront_distribution.web`(E1PP4QRS4HH998), `aws_wafv2_web_acl.web`(us-east-1), 리소스 `/{proxy+}` · 메서드 `GET /` · `ANY /{proxy+}` · 통합 2개. 이름 · 설정은 이번 PR 에서 **지금 값 그대로**.
- WAF `novelflow-web-plan` 은 이 이름으로 끝까지 둔다(Task 4b 결정 1 — 바꿔 달려면 Free 요금제를 해지했다 다시 가입해야 하고 재가입이 보장되지 않는다). CloudFront 배포는 이름 필드가 없다(결정 2). 둘 다 10b 에서 설명 · 태그만 바꾼다.

- [ ] **Step 1:** `import {}` 블록을 쓰고 `terraform plan -generate-config-out=<스크래치패드>/web-generated.tf` 로 **리포 밖에** 초안을 만든다(API 키 · 오리진 헤더 값과 계정 ID 가 평문으로 들어간다). 그 초안을 보고 `web.tf` 를 손으로 쓴다(읽기 전용 속성 · 기본값 · 값 제거). 배포(deployment)는 가져오지 않고 `aws_api_gateway_deployment` 를 새로 두며 `triggers` 는 메서드 · 통합 정의의 해시, `lifecycle { create_before_destroy = true }`. CloudFront 오리진 헤더 `x-api-key` 값은 `aws_api_gateway_api_key.web.value`. 끝나면 초안 파일을 지운다.
- [ ] **Step 2:** `make plan STACK=app` → `N to import, 0 to add, 0 to change, 0 to destroy`. 배포 리소스만 예외로 "생성 1"이 나오면 스테이지의 `deployment_id` 변경과 함께 허용한다(같은 정의로 새 배포 — 무해).
- [ ] **Step 3:** `git status` 에 `generated` 파일이 없는지 확인. PR(`chore/terraform-web-import`) → 머지 → apply → 다시 plan 이 변경 0.

### Task 9: 웹 API · 워머 코드

**Files:**
- Modify: `webapp/backend/api/main.py:70,79-83,943`, `webapp/backend/.env.example`, `utils/lambda_warmer.py`
- Create: `utils/test_lambda_warmer.py`

**Interfaces:**
- Produces: 백엔드 환경 변수 `DAILY_TABLE`(기본 `NovelRanks`), `CONTEST_TABLE_2025`(기본 `ContestStats2025`), `CONTEST_TABLE_2026`(기본 `NovelFlowContest2026`), `EPISODE_HISTORY_TABLE`(기본 `NovelFlowEpisodeHistory`). 기본값은 **옛 테이블 이름 그대로** 둔다 — 옛 Lambda 가 계속 동작해야 하며, 새 Lambda 는 Terraform 환경 변수로 `readerboard-*` 이름을 받는다(Task 17 에서 기본값을 새 이름으로 바꾼다). 환영 문구 `Welcome to Readerboard API`. 워머 환경 변수 `API_ENDPOINT`, `API_KEY_PARAM`.

- [ ] **Step 1: 실패하는 테스트** — `test_key_read_from_ssm_once`(가짜 ssm, 두 번 호출해도 1회, 헤더 `x-api-key` 에 그 값), `test_missing_param_logs_and_returns_200`(지금 동작 유지: 워머는 실패해도 200).
- [ ] **Step 2~4:** FAIL → 구현 → `cd utils && python -m unittest discover -p 'test_*.py'`, `cd webapp/backend && python -m unittest discover -s tests -p 'test_*.py'` PASS.
- [ ] **Step 5:** 로컬 `.env` 는 전환일까지 옛 테이블 이름을 적어야 한다 — `.env.example` 에 주석으로.
- [ ] **Step 6: Commit**

### Task 10a: 새 웹 리소스 만들기 (전환 없음)

**Files:**
- Modify: `infra/data/main.tf`(이 Task 에서는 `readerboard-web-<acct>` 버킷만), `infra/app/web.tf`
- Create: `infra/scripts/deploy_web.sh`, `infra/app/spa-rewrite.js`

**Interfaces:**
- Consumes: Task 8 가져온 리소스, Task 9 환경 변수.
- Produces:
  - 함수 `readerboard-web-api`(arm64 2048MB 30초, 환경 변수는 옛 테이블 이름 — `pipeline_stage != "live"` 동안, `HIDE_ADULT_CONTENT = "true"`, `jsondecode(award-ids)` 병합). 역할: 옛 · 새 테이블 이름 모두 읽기(`GetItem` · `Query` · `BatchGetItem` · `Scan`, 인덱스 포함).
  - `aws_lambda_permission`: `apigateway.amazonaws.com` 이 `readerboard-web-api` 를 호출(`source_arn = "${aws_api_gateway_rest_api.web.execution_arn}/*/*"`) — 없으면 전환 즉시 API 전체가 500.
  - `readerboard-web-warmer`(arm64 128MB 30초, 환경 변수 `API_ENDPOINT` · `API_KEY_PARAM`), 스케줄 `web-warmer` `rate(5 minutes)` 는 **DISABLED** — 옛 워머와 함께 돌면 `WarmerOnly` 계획(일 300건)을 둘이 나눠 써 429 가 난다.
  - CloudFront Function `readerboard-spa-rewrite`(지금 코드 그대로 — `aws cloudfront get-function --name novelflow-spa-rewrite --stage LIVE` 로 받아 커밋), OAC `readerboard-web`, 새 버킷 정책(`AWS:SourceArn` = 배포 ARN). 배포는 아직 옛 오리진 · 옛 Function.
  - `aws_api_gateway_deployment` 에 `lifecycle { create_before_destroy = true }`(Task 8 에서 두지 않았으면 여기서) — 없으면 통합이 바뀌어 배포가 교체될 때 스테이지가 참조 중인 옛 배포를 먼저 지우려다 실패한다.
- `deploy_web.sh`: OPERATIONS 「프론트」 그대로 — `npm run build` → `aws s3 sync dist/assets s3://<bucket>/assets --delete --cache-control 'public, max-age=31536000, immutable'` → `index.html` `no-cache` → 무효화 `/*`. 버킷 · 배포 ID 는 `terraform output`.

- [ ] **Step 1: 데이터 스택** — apply 순서는 `data` → `app` → `make web` 이다(`deploy_web.sh` 가 app 출력 `web_distribution_id` 를 읽는다). PR 머지 뒤 `make init STACK=data && make apply STACK=data`(버킷만 생성) → `make web` 으로 새 버킷에 프론트 올림.
- [ ] **Step 2:** `make plan STACK=app` → 생성만(가져온 리소스 변경 0) → `make apply STACK=app`.
- [ ] **Step 3: 새 API Lambda 직접 확인** — `aws lambda invoke` 로 API Gateway 프록시 이벤트(`/api/novels/rankings?date=<어제>`, `/api/available-dates`, 작품 상세 1개, 태그, 공모전 2026)를 옛 함수 · 새 함수에 똑같이 보내 본문을 정렬 비교(`python -m json.tool --sort-keys`). Expected: 다섯 개 모두 같음. 다르면 10b 로 가지 않는다.
  E2E(체크리스트 「웹」): `python scripts/e2e_shape.py snapshot --target old --out <스크래치>/old-now.json` 과 `snapshot --target mixed --out <스크래치>/mixed-now.json` 을 잇달아 떠서 `compare old-now.json mixed-now.json` 이 차이 없음(같은 테이블을 옛 · 새 함수가 읽으므로 차이는 새 함수 문제)이고, `compare docs/superpowers/specs/e2e-baseline/2026-12-08.json <스크래치>/mixed-now.json` 도 차이 없음(여기만 차이면 기준값 쪽 변화 — 체크리스트 「기준값을 다시 뜨는 경우」).

### Task 10b: 웹 전환과 이름 변경

**Files:**
- Modify: `infra/app/web.tf`

- [ ] **Step 1: plan** — 통합 URI 2개 → 새 함수(새 배포가 먼저 생기고 옛 배포 삭제), 오리진 → 새 버킷 + 새 OAC(`depends_on` 새 버킷 정책), 기본 동작 Function → 새 Function, 이름 변경(API `readerboard-web-api`, 계획 `readerboard-web` · `readerboard-warmer`, 키 `readerboard-web` · `readerboard-warmer` — provider 에서 키 `name` 은 그 자리 변경이라 값 유지), 새 워머 스케줄 ENABLED, WAF `novelflow-web-plan` 은 이름 그대로 `description` · 태그만 readerboard 로, CloudFront 는 `comment` · 태그만 readerboard 로(Task 4b 결정 1 · 2). Expected: 가져온 리소스는 변경(update in-place)만, 교체 0 — WAF 의 `description` 이 교체로 나오면 `description` 은 지금 값으로 두고 태그만 바꾼다(교체는 요금제에서 ACL 을 떼는 일이다).
- [ ] **Step 2: PR · 머지 · apply** (수집 시간대 밖). apply 직후 옛 워머 스케줄 `NP-Trend-Warmer-Schedule` DISABLED, `make web` 의 무효화를 한 번 더(새 오리진 기준).
- [ ] **Step 3: 확인** — 브라우저(ego-browser)로 사이트 첫 화면 한 번, 작품 상세 한 번. CloudWatch 에서 새 함수 오류 0 · 옛 함수 호출이 멈춤, 새 워머 로그 상태 200. 사용량 감시 다음 보고에서 API 사용량이 이어서 오름(같은 계획). E2E 체크리스트 「웹」 · 「보안」(10a Step 3 과 같이 `old` · `mixed` 를 잇달아 떠서 서로 · 기준값과 `compare` 차이 없음 — 옛 함수의 직접 호출 26회는 이 확인에서 온다, 키 없는 호출 403).
- [ ] **Step 4: 요금제 확인** — WAF 는 바꾸지 않는다(결정 1). 대신 `aws cloudfront get-distribution --id E1PP4QRS4HH998 --query 'Distribution.DistributionConfig.WebACLId'` 가 그대로 `novelflow-web-plan` 의 ARN 이고, 콘솔 요금제 화면에서 배포가 Free 요금제에 그대로 붙어 있는지 본다(오리진 · Function 변경이 요금제를 유지한다는 문서 문장이 없다 — 설계 「확인 결과」 1).

---

## 3단계 — 파이프라인

### Task 11: 파이프라인 코드의 이름을 환경 변수로

**Files:**
- Modify: `crawler/app.py:28-33`, `crawler/consolidate_data.py`(SSM 이름 · `NOTIFY_FUNCTION`), `data-pipeline/data_ingestion.py:22`, `data-pipeline/update_search_index.py`, `contests/2026/contest_id_collector/app.py:80`, `contests/2026/contest_detail_parser/parser.py:21,34`, `contests/2026/contest_detail_parser/app.py:112`(문서 문자열), `scripts/*.py`(아래 표의 기본값)
- Rename + Modify: `crawler/NovelFlowCrawlerWorkflow.json` → `crawler/daily.asl.json`, `crawler/NovelFlowCrawlerExpressWorkflow.json` → `crawler/daily-details.asl.json`, `contests/2026/contest_detail_parser/NovelFlowContest2026DMapWorkflow.json` → `contest-2026.asl.json`
- Create: `data-pipeline/test_update_search_index.py`

**Interfaces:**
- Produces:
  - 크롤러 환경 변수 `NOVELPIA_ID_PARAM`, `NOVELPIA_PASSWORD_PARAM`, `AUTH_COOKIE_PARAM`, `EPISODE_HISTORY_TABLE`, `NOTIFY_FUNCTION`(기본값은 새 이름).
  - 검색 동기화 `ALGOLIA_ADMIN_KEY_PARAM`(값은 SSM 에서 한 번 읽어 캐시, 못 읽으면 예외 — 스트림 재시도).
  - 파서 `CONTEST_TABLE`(기본 `readerboard-contest-2026`).
  - 템플릿 변수(세 ASL 공통 이름): `${daily_ranks_table}`, `${contest_2026_table}`, `${details_queue_url}`, `${notify_function_arn}`, `${get_ranking_function_arn}`, `${get_novel_data_function_arn}`, `${consolidate_function_arn}`, `${daily_details_state_machine_arn}`, `${contest_*_function_arn}`(id-collector · resolve-date · parser · consolidate), `${contest_2026_bucket}`, `${raw_bucket}`. `YOUR_*` 자리표시자는 남기지 않는다.
  - `scripts/` 기본값: `NovelRanks` → `readerboard-daily-ranks`, `NovelFlowContest2026` → `readerboard-contest-2026`, `NovelFlowEpisodeHistory` → `readerboard-episode-history`, `ContestStats2025` → `readerboard-contest-2025`, 버킷 접두 `novelflow-raw-html-` · `novelflow-contest-2026-` → `readerboard-raw-html-` · `readerboard-contest-2026-`, `/NP-Trend/AUTH_COOKIES` → `/readerboard/daily/auth-cookies`.

- [ ] **Step 1: 실패하는 테스트** — `test_admin_key_from_ssm`(가짜 ssm 에서 읽은 값으로 클라이언트 생성), `test_admin_key_failure_raises`.
- [ ] **Step 2~4:** FAIL → 구현 → 폴더별 테스트 전부 PASS, `bash scripts/check_copies.sh` 통과(`raw_store.py` · `extract.py` · `episode_history.py` 사본은 건드리지 않음).
- [ ] **Step 5:** `grep -rnE 'YOUR_AWS|YOUR_[A-Z_]+_FUNCTION_NAME' crawler contests/2026` → 출력 없음.
- [ ] **Step 6: Commit** — 이 코드는 옛 Lambda 에 배포되지 않는다(옛 배포 방법을 더 쓰지 않음). 옛 Lambda 는 지금 코드로 전환일까지 돈다.

### Task 12: data 스택 — 파이프라인 버킷과 ECR

**Files:**
- Modify: `infra/data/main.tf`

**Interfaces:**
- Produces: 버킷 `readerboard-daily-<acct>`, `readerboard-raw-html-<acct>`, `readerboard-contest-2026-<acct>`(각각 지금 버킷의 버전 관리 · 수명 주기 · 암호화를 인벤토리 §3 대로; 2026 버킷은 이전 버전 30일 · 최근 10개 유지 · 미완료 업로드 7일), ECR `readerboard/crawler` · `readerboard/contest-2026-parser`(MUTABLE, 수명 주기 최신 2개). 모두 `prevent_destroy`. 출력은 이름만(app 은 이름 규칙으로 찾는다).

- [ ] **Step 1:** 작성 → `make plan STACK=data` → 생성만.
- [ ] **Step 2:** PR 은 Task 13 과 함께. 머지 뒤 `make apply STACK=data` → `make images` → 두 저장소에 태그 하나씩.

### Task 13: app 스택 — 데일리 · 적재 · 검색 동기화 · 2026 공모전

**Files:**
- Create: `infra/app/daily.tf`, `infra/app/contest2026.tf`
- Modify: `infra/app/main.tf`(`variable "pipeline_stage"` — `validation` 으로 세 값만)

**Interfaces:**
- Consumes: Task 7 모듈 · 알림 출력, Task 11 템플릿 변수 · 환경 변수, Task 12 버킷 · ECR 이름, Task 3 `var.images`.
- Produces (설정 값은 인벤토리 §1 · §4 · §5 · §7 · §8 그대로, 이름만 새것):
  - Lambda: `readerboard-daily-get-ranking`(이미지, 1024MB 300초), `-get-novel-data`(이미지, 256MB 300초), `-consolidate`(zip, 1769MB 300초), `readerboard-daily-ingest`(128MB 30초), `readerboard-search-sync`(128MB 30초), `readerboard-contest-2026-id-collector`(900초 256MB, 비동기 재시도 0, `START_ID=455000`, `CONTEST_FIRST_ID=455325`), `-resolve-date`(120초 256MB), `-parser`(이미지, 명령 `parser.parse_dmap_batch`, 290초 512MB), `-consolidate`(600초 512MB, 핸들러 `consolidate_contest_data.handler_dmap`). 크롤러 두 함수의 이미지 명령(CMD) 차이는 `aws lambda get-function-configuration --query ImageConfigResponse` 로 확인해 그대로.
  - 상태 머신: `readerboard-daily`(STANDARD), `readerboard-daily-details`(EXPRESS, 로그 ALL + 실행 데이터, 30일), `readerboard-contest-2026`(STANDARD). 정의는 `templatefile()` 후 `jsonencode(jsondecode(...))`(잘못된 JSON 이면 plan 이 실패).
  - 상태 머신 역할(머신별): 해당 Lambda 호출, 데일리는 `sqs:PurgeQueue` · RUN_LOCK `dynamodb:PutItem` · Express `states:StartExecution`/`DescribeExecution`/`StopExecution` · 관리형 규칙 `events:PutTargets`/`PutRule`/`DescribeRule`; Express 는 로그 전달 권한; 2026 은 `deploy.sh` 의 인라인 정책 4개와 같은 범위(버킷 이름만 새것) + Distributed Map 자식 실행 권한.
  - 큐: `readerboard-daily-details`, `readerboard-daily-schedule-dlq`, `readerboard-search-sync-dlq`(인벤토리 §4 설정).
  - 스케줄(그룹 `readerboard`): `daily`(cron 21:00, 재시도 185 · 900초, DLQ, 입력 `{"scheduled": true}` — 지금 입력 확인), `contest-2026-daily`(00:00, 1800초 · 185, `{"skip_discovery":true}`), `contest-2026-prep`(항상 DISABLED). `state = var.pipeline_stage == "live" ? "ENABLED" : "DISABLED"`(prep 제외).
  - 알람(→ `readerboard-alerts`): `readerboard-daily-no-success-26h`, `readerboard-daily-schedule-dlq`, `readerboard-daily-ingest-errors`, `readerboard-contest-2026-no-success-26h`, `readerboard-contest-2026-collector-errors`(지금 설정 그대로). 알람 상태 규칙은 접두로 이미 잡힌다(Task 7).
  - `pipeline_stage != "built"` 일 때만: 데일리 버킷 → 적재 S3 알림(+ 권한), `readerboard-daily-ranks` 스트림 → 검색 동기화 ESM(LATEST, 배치 100, 재시도 3, 실패 → DLQ; 스트림 ARN 은 `data "aws_dynamodb_table"`). 이 데이터 소스도 같은 조건으로만 만든다.
  - 빠지기 쉬운 권한(코드에서 확인한 것):
    - `readerboard-daily-get-ranking`: `ssm:GetParameters`(복수형, `crawler/app.py` `get_credentials`) on novelpia 두 개, `ssm:PutParameter` on `/readerboard/daily/auth-cookies`(쿠키 저장 — 어느 함수가 쓰는지 `_store_auth_cookies` 호출 위치로 확인), SecureString 이므로 `kms:Decrypt`(`kms:ViaService` = SSM).
    - `-get-novel-data` · 공모전 수집기: `ssm:GetParameter` on auth-cookies + `kms:Decrypt`.
    - `readerboard-daily-consolidate` 와 세 상태 머신 역할: `lambda:InvokeFunction` on `readerboard-notify`.
    - `readerboard-search-sync`: `sqs:SendMessage` on `readerboard-search-sync-dlq`(ESM 실패 대상은 함수 역할로 보낸다).
    - 공모전 파서: 원본 버킷 `contest/2026/*` 쓰기 · 읽기, 상태 버킷 쓰기(`history-results/` 등), `readerboard-contest-2026` 읽기, `readerboard-episode-history` 읽기 · 쓰기.
  - 순서(`depends_on`): S3 알림 → 적재 Lambda 권한, ESM → 검색 동기화 역할 정책, Express 상태 머신 → 로그 전달 정책.

- [ ] **Step 1:** 작성 → `make plan STACK=app`.
- [ ] **Step 2: 확인** — plan 에 `aws_s3_bucket_notification` · `aws_lambda_event_source_mapping` 이 **없고**, 스케줄 상태가 모두 DISABLED. 이미 있는 리소스의 변경 · 삭제 0.
- [ ] **Step 3: PR** `feat/terraform-pipeline`(Task 11~14) → 머지 → `make apply STACK=data` → `make apply STACK=app`.
- [ ] **Step 4: 부분 확인(쓰기 없음)** — 데일리 `test_mode` 입력으로 `readerboard-daily` 한 번. `test_mode` 는 노벨피아에 로그인해 랭킹 목록 한 번만 받고(상세 크롤 · purge · 날짜 잠금 · 마감 · DynamoDB 쓰기 없음) 끝난다, `readerboard-notify` 에 가짜 실패 이벤트. 오류 0.

### Task 14: 테이블 이전 스크립트

**Files:**
- Create: `infra/scripts/migrate_tables.py`, `infra/scripts/test_migrate_tables.py`

**Interfaces:**
- Produces:
  - `TABLES = {"NovelRanks": "readerboard-daily-ranks", "NovelFlowEpisodeHistory": "readerboard-episode-history", "NovelFlowContest2026": "readerboard-contest-2026", "ContestStats2025": "readerboard-contest-2025"}`.
  - `import_request(describe: dict, bucket: str, export_arn: str, export_prefix: str, new_name: str) -> dict` — `describe_table` 결과에서 키 스키마 · 속성 정의 · GSI(이름 · 키 · 프로젝션) · `PAY_PER_REQUEST` 를 옮기고, 스트림 · 태그 · 용량 필드는 넣지 않는다. 형식 `DYNAMODB_JSON`, 압축 `GZIP`. `S3KeyPrefix` 는 그 내보내기의 데이터 폴더 `<export_prefix>/AWSDynamoDB/<export-id>/data/` 로 좁힌다(manifest 파일 · 다른 회차 내보내기가 섞이지 않게).
  - 하위 명령: `prepare`(옛 테이블 PITR 켬 → `PointInTimeRecoveryStatus == ENABLED` 까지 대기 · 온디맨드 백업 `pre-migration-<날짜>` · 임시 버킷 `readerboard-migration-<acct>` 생성 — 공개 차단 · SSE-S3), `export --table OLD`(내보내기 ARN 을 `infra/build/exports.json` 에 기록), `import --table OLD [--rehearsal]`(끝나면 `--rehearsal` 이면 태그 `Rehearsal=true`, 데일리 테이블이면 스트림 `NEW_AND_OLD_IMAGES` 켬), `wait`, `count --table OLD`(옛 · 새 병렬 Scan `Select=COUNT` 비교), `drop-rehearsal --table NEW`.
  - `drop-rehearsal` 은 태그 `Rehearsal=true` 이고 삭제 방지가 꺼진 테이블만 지운다. 그 밖이면 `SystemExit`.

- [ ] **Step 1: 실패하는 테스트**

```python
def test_import_request_copies_keys_and_gsis(self):   # NovelRanks 모양 describe → GSI 2개 · 키 · 온디맨드, StreamSpecification 없음
def test_import_request_no_gsi(self):                 # NovelFlowEpisodeHistory 모양 → GlobalSecondaryIndexes 키 없음
def test_import_prefix_is_export_data_folder(self):   # S3KeyPrefix == "<prefix>/AWSDynamoDB/<export-id>/data/"
def test_prepare_waits_for_pitr(self):                # describe_continuous_backups 가 ENABLING → ENABLED 될 때까지 export 를 부르지 않음
def test_drop_refuses_untagged_or_protected(self):    # 태그 없음 · 삭제 방지 켬 → SystemExit, delete_table 호출 0
def test_drop_rehearsal_copy(self):                   # 태그 있음 + 보호 꺼짐 → delete_table 1회
```

- [ ] **Step 2~4:** FAIL → 구현 → PASS
- [ ] **Step 5: Commit**

### Task 15: 미리 옮기기와 리허설 (전환 전날, 01:00~18:00)

**Files:**
- Modify: `infra/app/terraform.tfvars`(`pipeline_stage = "rehearsal"`) — PR `chore/pipeline-rehearsal`

**Interfaces:**
- Consumes: Task 12~14 전부.

- [ ] **Step 1: 미리(리허설 며칠 전 가능)** — `migrate_tables.py prepare` → `export --table ContestStats2025` → `wait` → `import --table ContestStats2025`(최종본, 태그 없음. 내보내기가 COMPLETED 이고 6시간 안이어야 한다 — 아니면 스크립트가 거절) → `count` 같음. 이 테이블은 전환일에 data 스택이 import 한다.
- [ ] **Step 2: 리허설 사본** — 나머지 3개 `export` → `wait` → `import --rehearsal`. (`--allow-old-export` 는 일부러 오래된 내보내기를 쓸 때만 — 일반 절차에는 쓰지 않는다. `--rehearsal` 을 빼먹으면 `drop-rehearsal` 이 거절하는 사본이 남는다(안전한 쪽) — 확인한 뒤 손으로 지운다.)
  - rehearsal PR(`chore/pipeline-rehearsal`)은 데일리 사본이 만들어진 뒤에 올린다(CI plan 이 스트림 ARN 때문에 `data.aws_dynamodb_table` 을 읽으므로 사본이 없으면 실패한다) — 가져오기가 끝난 뒤 올려야 CI plan 이 통과한다.
- [ ] **Step 3: 버킷 복사** — `aws s3 sync s3://<옛> s3://<새>` 3개(데일리 · 원본 · 2026 상태). 원본 버킷에는 2025 공모전 목록도: `aws s3 sync s3://np-trend-contest-2025 s3://readerboard-raw-html-<acct>/archive/contest-2025/`.
- [ ] **Step 4: 연결** — rehearsal PR 머지 → `make apply STACK=app`(S3 알림 · ESM 생성). `copy_params.py --only /readerboard/daily/auth-cookies --overwrite`.
- [ ] **Step 5: 실제 쓰기 실행**
  - `readerboard-daily` 를 입력 `{"scheduled": true}` 로 한 번 — 날짜 잠금(`AcquireRunLock`)까지 탄다. 데일리 잠금은 IAM 오류도 잡고 넘어가므로(`States.ALL` → 계속) 성공만 보지 말고 사본에 `RUN_LOCK#<오늘>` 항목이 생겼는지 본다(사본은 전환일에 지워진다).
  - `readerboard-contest-2026` 을 어제 날짜 `reprocess` 로 한 번.
  - 스케줄러 실행 확인: 그룹 `readerboard` 에 한 번만 도는 스케줄(`at(<5분 뒤>)`, 대상 `readerboard-daily`, 입력 `{"test_mode": true}`, 데일리 스케줄과 같은 역할 · DLQ)을 CLI 로 만들어 실행이 시작되는지 보고 지운다.
- [ ] **Step 6: 리허설로 못 타는 경로의 권한** — `aws iam simulate-principal-policy` 로 아래가 모두 `allowed`:
  - 공모전 상태 머신 역할 → `dynamodb:PutItem` on `readerboard-contest-2026`(공모전 잠금은 조건 실패만 잡아서 권한이 없으면 자정 실행이 곧바로 실패한다).
  - 공모전 파서 역할 → 원본 버킷 `contest/2026/<날짜>/x` `s3:PutObject`, 상태 버킷 `runs/x` `s3:PutObject`, `readerboard-contest-2026` `dynamodb:BatchGetItem`, `readerboard-episode-history` `dynamodb:GetItem` · `PutItem`(실제 코드가 쓰는 액션으로).
  - 공모전 상태 머신 역할 → 상태 버킷 `history-results/x` `s3:PutObject`(ResultWriter — 파서가 아니라 상태 머신 역할이 쓴다).
  - 공모전 수집기 역할 → auth-cookies `ssm:GetParameter`, 상태 버킷 읽기 · 쓰기 · `s3:ListBucket`.
  - 스케줄러 역할은 둘이다: 공모전 스케줄러 역할 `readerboard-contest-2026-scheduler` → `states:StartExecution` on `readerboard-contest-2026`, 데일리 스케줄러 역할 `readerboard-daily-scheduler` → `sqs:SendMessage` on `readerboard-daily-schedule-dlq`.
- [ ] **Step 7: 확인** — 실행 둘 다 SUCCEEDED, 새 Lambda 로그 오류 0, 사본 `readerboard-daily-ranks` 에 오늘 날짜 항목 · `STATS#<오늘>` · `RSNAP#<오늘>` · `RUN_LOCK#<오늘>`, `readerboard-episode-history` 갱신 시각 오늘, 적재 · 검색 동기화 Lambda 호출 성공(DLQ 0), 공모전 사본에 어제 날짜 값이 옛 테이블과 같음(작품 3개 표본 비교). 문제가 있으면 고친 뒤 같은 날 다시 하거나 전환일을 미룬다.
- [ ] **Step 8: E2E(체크리스트 「리허설」)** — 먼저 `python scripts/e2e_shape.py snapshot --target old --out <스크래치>/old-now.json` → `compare` 기준값(`docs/superpowers/specs/e2e-baseline/2026-12-08.json`) 차이 없음(기준값이 아직 유효한지 — 지난 날짜 sha256 이 다르면 체크리스트 「기준값을 다시 뜨는 경우」). 그다음 `snapshot --target new --daily-date <오늘> --contest-date <어제> --out <스크래치>/rehearsal.json` → `compare` 기준값: 데일리 · 공모전 절의 형식 · 개수 · 특수 항목이 같음(웹 절은 새 함수가 아직 옛 테이블을 읽는다).

### Task 16: 전환일 (01:00 이후, 데일리 전)

**Files:**
- Modify: `infra/data/main.tf`(테이블 4개 + `import {}` 블록, PITR · 삭제 방지 · 데일리 스트림), `infra/app/terraform.tfvars`(`pipeline_stage = "live"`) — PR `chore/pipeline-live`(가져오기가 끝난 뒤 올려야 CI plan 이 통과한다)

- [ ] **Step 1:** 00:00 공모전 실행이 SUCCEEDED 로 끝났는지 먼저 본다. 그다음 E2E 용으로 옛 시스템의 마지막 날을 떠 둔다: `python scripts/e2e_shape.py snapshot --target old --out <스크래치>/cut-old.json`(기본 날짜 — 출력 줄의 데일리 · 공모전 날짜를 Step 5 에 쓴다). 그 뒤 옛 스케줄 `run-np-trend-crawler-daily` · `NovelFlowContest2026Daily` DISABLED.
- [ ] **Step 2:** `drop-rehearsal` 3개 → `export` 3개 → `wait` → `import` 3개(태그 없음).
- [ ] **Step 3:** `aws s3 sync --delete` 옛 → 새 3개(리허설이 쓴 파일을 지우고 어젯밤 공식 파일을 들임 — 데일리 알림이 어제 파일을 한 번 적재해도 같은 값). 원본 버킷은 `--exclude 'archive/*'` — 없으면 Task 15 Step 3 에서 옮긴 2025 공모전 목록이 지워지고 4단계에 출처 버킷까지 지워져 영구 유실된다. 끝나면 `aws s3 ls s3://readerboard-raw-html-<acct>/archive/contest-2025/ --recursive | wc -l` 이 출처 객체 수와 같은지 본다.
- [ ] **Step 4:** PR `chore/pipeline-live` → CI plan: data 는 "가져오기 4 · 변경 4(PITR · 보호 · 스트림)" 외 0, app 은 ESM 교체(새 스트림 ARN) · 스케줄 2개 ENABLED · 웹 API 환경 변수 변경. 머지 → `make apply STACK=data` → `make apply STACK=app`.
- [ ] **Step 5: 확인** — `count` 4개 같음, 웹 API 직접 호출 다섯 개가 Task 10a Step 3 결과와 같음, 사이트 한 번.
  E2E(체크리스트 「전환일」): Step 1 에서 뜬 cut-old 와 같은 날짜로 `snapshot --target new --daily-date <그 데일리 날짜> --contest-date <그 공모전 날짜> --out <스크래치>/cut-new.json` → `compare cut-old.json cut-new.json` 이 **차이 없음**(같은 데이터를 옮겼으므로 최신 엔드포인트까지 같아야 한다)이고 `compare` 기준값도 차이 없음.
- [ ] **Step 6: 첫 실행 지켜보기** — 21:00 `readerboard-daily`, 00:00 `readerboard-contest-2026` SUCCEEDED. 실패해 자동 재실행도 실패하면 마감(21:15 · D+1 00:30) 전에 옛 상태 머신을 손으로 돌리고(옛 스케줄은 켜지 않는다), 원인을 고친 뒤 「설계와 달라진 점」 4 대로 그 날짜 파일을 새 버킷으로 복사한다. 공모전은 원본 `contest/2026/<날짜>/` 와 함께 옛 상태 버킷의 `runs/<날짜>/`(자정 실행의 기대 목록 `expected.json` — 없으면 `reprocess_index` 가 `ReprocessIncomplete` 로 거절)도 새 상태 버킷으로 복사한 뒤 새 `reprocess`.
- [x] **Step 7: 전환 뒤 7일 매일 E2E** — 그림자 운영은 하지 않는다(Task 4b 결정 6). 매일 아침(공모전 01:00 이후) `snapshot --target new --out <스크래치>/<날짜>.json`(기본 날짜 = 새 파이프라인이 쓴 마지막 날) → `compare` 기준값이 차이 없음. 차이가 나면 체크리스트 「차이 읽는 법」대로 가른다. 7일 동안 차이 없으면 4단계로 간다.

### Task 17: 문서와 옛 배포 스크립트 정리

**Files:**
- Modify: `docs/OPERATIONS.md`(배포 절 → "머지 → `make apply`", 크롤러 · zip · 웹 절을 Makefile 명령으로, 콘솔에서 Lambda 설정을 바꾸지 않는다 · 비밀값 갱신 방법 · 이름 표), `docs/ARCHITECTURE.md`, `CLAUDE.md`(배포 · 리소스 이름 규칙 · `deploy.sh` 언급 · 배포 태그 `app-v*`/`data-v*`), `README.md`, `docs/DECISIONS.md`(Task 2 항목에 결과 추가가 아니라 새 항목이 필요하면 새로)
- Delete: `contests/2026/deploy.sh`, `scripts/setup_episode_history.sh`

- [x] **Step 0:** `webapp/backend/api/main.py` 환경 변수 기본값 4개를 `readerboard-*` 새 이름으로 바꾼다(Task 9 에서 옛 이름으로 둔 것). (건너뜀 — Task 9 이후 이미 새 이름이었다. 2026-12-16 확인)
- [x] **Step 1:** `grep -rnE 'deploy\.sh|NpTrend|np-trend|NovelFlow[A-Z]|novelflow-|NovelRanks|ContestStats2025' docs/OPERATIONS.md docs/ARCHITECTURE.md CLAUDE.md README.md` → 역사 설명 외 0.
- [x] **Step 2: Commit** → PR → 머지 → 첫 배포 태그 `app-v1.0.0` · `data-v1.0.0`. (배포 태그 부분은 대체됨 — 태그 없이 머지하면 CD 가 배포한다, DECISIONS 2026-12-09)

---

## 4단계 — 일주일 뒤 정리

### Task 18: 옛 리소스 지우기

**Files:**
- Create: `infra/scripts/retire_legacy.py`, `infra/scripts/test_retire_legacy.py`
- Modify: `utils/discord_notify.py`(옛 키 제거), `infra/app/notify.tf`(`legacy_*` 제거), `infra/app/web.tf`(웹 API 역할에서 옛 테이블 제거, `local.web_tables` 의 `var.pipeline_stage` 조건을 없애고 새 이름만 남김), `infra/app/main.tf` · `terraform.tfvars`(`pipeline_stage` 제거 — 항상 live 로 고정. `count` 를 없애면 주소가 `[0]` 에서 바뀌므로 S3 알림 · 적재 권한 · ESM · 스트림 데이터 소스마다 `moved { from = X[0]  to = X }` 를 함께 넣는다 — 없으면 알림 · ESM 이 지워졌다 다시 생긴다)

**Interfaces:**
- Produces: `LEGACY` — 서비스별 옛 이름 목록(Lambda 18, 상태 머신 4, 큐 5, 스케줄 6, 규칙 2, 알람 5, SNS 1, ECR 3, 테이블 4, 버킷 5(프론트 포함 — 테스트 테이블 · 버킷 2개씩은 Task 7 Step 7 에서 이미 지움), SSM 4 + `/NP-Trend/Contest2025/*`, IAM 역할 · 정책, ECS 클러스터 · 작업 정의 · CFN 스택, 옛 CloudFront Function · OAC), 임시 버킷 `readerboard-migration-<acct>`. `plan(clients) -> list[tuple[str, str, bool]]`(종류, 이름, 있음). `--execute` 없으면 목록만. 운영 테이블 4개는 지우기 전 온디맨드 백업 `final-<날짜>` → 백업 `AVAILABLE` 대기 → 삭제 방지 끄기 → 삭제. `final-*` 이 생기면 `pre-migration-*` 백업을 지운다. 버전 관리 버킷은 모든 버전을 지운 뒤 버킷 삭제. 이름이 `kei-health` 로 시작하면 어떤 경우에도 대상에서 뺀다. WAF `novelflow-web-plan` 은 목록에 넣지 않는다(이름 그대로 운영 — Task 4b 결정 1).
- 옛 로그 그룹(옛 Lambda · 상태 머신 · Lambda 없는 것 · 2025 파이프라인)은 **지우지 않고** `put_retention_policy(retentionInDays=365)` 만 건다(Task 4b 결정 3 — 조사에 쓸 수 있게 두고 기록은 1년 뒤 저절로 사라진다. 빈 그룹은 비용 0). 목록에는 `log-retention` 종류로 나온다.

- [x] **Step 1: 실패하는 테스트** — `test_dry_run_deletes_nothing`, `test_never_touches_kei_health`(목록에 섞어 넣어도 제외), `test_old_log_groups_get_retention_not_deleted`(`delete_log_group` 0회, `put_retention_policy(365)` 1회씩), `test_waf_never_listed`, `test_table_delete_order`(호출 순서: create_backup → describe_backup 이 AVAILABLE → update_table(DeletionProtectionEnabled=False) → delete_table), `test_pre_migration_backups_removed`(final 백업 뒤 pre-migration 백업 delete_backup).
- [x] **Step 2~4:** FAIL → 구현 → PASS
- [x] **Step 5:** 코드 · Terraform 의 옛 이름 제거 PR → 머지 → apply(plan: 규칙 패턴 · 역할 정책 변경과 `moved` 만, 생성 · 삭제 0).
- [x] **Step 6:** `python infra/scripts/retire_legacy.py` 목록을 사용자에게 보인다 → 승인 → `--execute`.
- [x] **Step 7:** 관리자 IAM 사용자 이름 변경 `aws iam update-user --user-name <현재 이름> --new-user-name readerboard-admin`(사용자 승인, 키 유지 — 바로 `aws sts get-caller-identity` 로 확인).
- [x] **Step 8: 최종 확인** — `retire_legacy.py` 다시 → 남은 것 0(남는 옛 이름은 WAF `novelflow-web-plan` 과 보존 365일을 건 옛 로그 그룹뿐). 30일 뒤 지울 `final-*` 백업을 메모리에 남긴다(보관 비용 월 약 $0.12).

---

## 비용 확인 (리뷰용 요약)

서울 리전 단가 기준 근삿값(정확한 값은 Task 1 에서 요금표로 확인해 고친다). 가져오기는 압축을 푼 `DYNAMODB_JSON` 크기로 과금되며 테이블 크기의 약 2배로 잡았다.

| 항목 | 예상 |
|---|---|
| 테이블 내보내기(약 $0.11/GB) — ContestStats2025 1회 + 나머지 3개 2회, 합 약 1.7GB | 약 $0.2 |
| 테이블 가져오기(약 $0.17/GB, 압축 해제 약 3.4GB) | 약 $0.6 |
| 옛 테이블 PITR 2개(prepare 부터 4단계까지 약 3주, 0.9GB) | 약 $0.15 |
| `pre-migration-*` 백업(1.2GB, 약 3주 — 4단계에서 지움) | 약 $0.1 |
| `final-*` 백업(30일 뒤 지움) | 약 $0.14 |
| 임시 내보내기 버킷 · 버킷 복사 요청료 · 일주일 이중 보관(S3 약 2.6GB) | 몇 센트 |
| 리허설 실행 1회(상태 전이 · Lambda) | 몇 센트 |
| **일회성 합계** | **약 $1.3** — 3단계 전에 그달 지출 + $1.5 가 예산 $5 안인지 확인 |
| 계속: 새 PITR(데일리 · 2025 테이블 약 0.9GB) | 월 약 $0.2 |
| WAF: 옛 ACL `novelflow-web-plan` 을 이름 그대로 가져온다(Task 4b 결정 1) — Free 요금제 안 | 0 |
| 알람: 전환 기간 옛 5 + 새 5 | 무료 10개 안(다른 프로젝트 알람이 있으면 개당 월 $0.10) |
| SSM SecureString(기본 키 `aws/ssm`) 읽기 — 콜드 스타트마다 1회 캐시 | 0 |
| ECR 최신 2개 | 계층 공유로 거의 0 |
| 로그 보존 365일(수집 · 적재 · 알림) · 30일(웹 · 워머 · Express), 옛 로그 그룹 365일 | 지금(무기한 · 25개 · 약 550MB · 월 약 2센트)보다 줄어듦 |
