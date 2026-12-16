# 운영 / 배포

각 컴포넌트의 배포 방식과 재배포 체크리스트입니다. 아키텍처는 [ARCHITECTURE.md](./ARCHITECTURE.md)를 참고하세요.

## 배포 방식 요약

| 컴포넌트 | 방식 |
|----------|------|
| `crawler/`, `contests/2026/` | Terraform app 스택(zip) — main 에 머지하면 CD 가 배포. 아래 「머지 = 배포」 · 「크롤러 · 2026 공모전 파서」 |
| `data-pipeline/` | Terraform app 스택(zip) — 머지하면 CD 가 배포. `infra/scripts/build.py` 가 묶는다 |
| `webapp/backend/` | Lambda `readerboard-web-api`(Mangum, zip) — 머지하면 CD 가 배포(app 스택) |
| `webapp/frontend/` | 머지하면 CD 가 배포(`build` 잡이 빌드 → `deploy` 잡이 S3 → CloudFront `/index.html` 무효화) |

## 머지 = 배포 (CD, 2026-12-09)

main 에 머지(push)하면 `.github/workflows/ci.yml` 이 테스트 뒤 배포합니다(DECISIONS 2026-12-09 「머지하면 CI 가 배포한다」).

- `build` 잡(AWS 자격 증명 없음): `build.py zips` · 프론트 `npm ci` · `npm run build` → 아티팩트 `deploy-inputs`(보관 1일).
  프론트 빌드 값은 저장소 변수 `VITE_API_BASE_URL` · `VITE_ALGOLIA_APP_ID`, 저장소 비밀 `VITE_ALGOLIA_SEARCH_API_KEY` — 하나라도 비면 빌드 전에 멈춘다.
- `deploy` 잡(environment `production`, 배포 브랜치 main 하나, 비밀 `AWS_APPLY_ROLE_ARN` → 역할 `readerboard-ci-apply`):
  수집 시간(KST 20:45~21:20 · 23:45~01:00)에 시작하면 끝날 때까지 기다림(`infra/scripts/deploy_gate.py`) → data → app → web(`SKIP_BUILD=1 make -C infra web`).
  plan 요약(주소 · 동작)은 잡 요약에 남는다. data 에 교체 · 삭제가 있으면 apply 하지 않고 실패한다.
- **실행 보기:** `gh run list --workflow CI --branch main -L 1` → `gh run watch <id> --exit-status`. 머지한 세션이 끝까지 보고 결과를 사용자에게 알린다.
- **실패하면:** 공개 로그라 요약과 `Error:` 줄만 찍힌다(없으면 어느 스택 · 단계인지만). 원인은 로컬 `make -C infra init STACK=<s>` → `make -C infra plan STACK=<s>` 로 보고, 고치는 PR 을 머지하면 다시 배포된다.
  - `data 에 교체 · 삭제가 있어 배포하지 않습니다`: 의도한 변경인지 확인하고, 사용자 승인 뒤 로컬 `make -C infra apply STACK=data`.
  - 상태 잠금이 남음(`Error acquiring the state lock` — 앞 배포가 중간에 끊긴 경우): 도는 배포가 없는지 확인하고 `terraform -chdir=infra/<s> force-unlock <잠금 ID>`(ID 는 오류 줄에 있다).
- **비상 로컬 apply:** CD 가 고장 나 고치는 PR 로도 안 될 때만, 사용자 승인 뒤 수집 시간 밖에서 `make -C infra apply STACK=<s>`. 다음 머지의 배포가 main 기준으로 다시 맞춘다.
- 배포 태그는 없다 — main 이 곧 배포 상태이고 롤백은 revert PR 이다. 콘솔에서 바꾼 것은 다음 배포가 되돌린다.

## 크롤러 · 2026 공모전 파서 (zip)

2026-12-09 부터 모든 Lambda 가 zip 입니다(DECISIONS 2026-12-09 「모든 Lambda 는 zip」). `infra/scripts/build.py` 가 묶고 Terraform 이 올립니다.

머지하면 CD 가 배포합니다. 비상 로컬 배포는 `make -C infra apply STACK=app`(zips → apply, 수집 시간 밖, 사용자 승인).

- crawler zip 은 Lambda 두 개(`readerboard-daily-get-ranking` · `-get-novel-data`)가 핸들러만 달리 씁니다.
- **브라우저 로그인 대체 경로(당분간):** `readerboard-daily-get-ranking-browser` 는 2026-12-09 까지 운영한 Playwright 이미지를 digest 로 고정한 함수입니다.
  requests 로그인이 `LoginFailed` 로 끝나면 상태 머신(`GetRankingWithBrowser`)이 이 함수로 다시 받고 Discord 에 멘션으로 알립니다. 다시 빌드하지 않습니다.
  경로 확인: 상태 머신 `readerboard-daily` 를 `{"test_mode": true, "fail_login": true}` 로 실행 → `TestRunDone`, 알림 1건(시험 표시). 쓰기는 없습니다.

## 적재 · consolidate · 검색 동기화 (zip)

`data-pipeline/` 과 `crawler/consolidate_data.py` 도 CD 가 `infra/scripts/build.py` 로 묶어 올립니다. 묶음 목록(`PACKAGES`)이 각 zip 의 파일을 정합니다.

- `readerboard-daily-ingest` 는 `data_ingestion.py` 와 `tag_stats.py` **둘 다** 있어야 합니다(`tag_stats.py` 가 빠지면 import 오류로 적재 전체가 멈춘다).
- `readerboard-daily-consolidate` 는 `raw_store.py` 와 `zstandard` 가 함께 들어가야 합니다(원본 묶음 압축). `zstandard` 는 C 확장이라
  Lambda 런타임(x86_64)에 맞는 휠을 `build.py` 가 받아 묶습니다(`pins`, `platform`).

## 웹 (백엔드 · 프론트)

main 에 머지하면 CD 가 백엔드(app) → 프론트(web) 순서로 올린다(새 백엔드가 먼저 있어야 새 화면이 부르는 API 가 있다). 태그는 걸지 않는다.
웹 리소스는 `infra/app/web.tf` 가 관리한다. 로컬에서 plan 을 볼 때 처음 한 번 `make -C infra init STACK=app`(과 프론트용 `STACK=data`).

**백엔드** — Lambda `readerboard-web-api`(zip, Python 3.13, arm64, 핸들러 `api.main.handler`). CD 의 app 배포가
`webapp/backend/api/*.py` 와 `requirements.lambda.txt` 의 arm64 휠을 묶어(`infra/scripts/build.py`) 올린다 — PR 의 plan 댓글에 `module.web_api` 만 바뀌는지 본다.
함수 설명에는 묶음 해시가 찍힌다(손으로 `--description` 을 바꾸면 다음 배포가 되돌린다).
- 환경 변수도 Terraform 이 넣는다(`infra/app/web.tf`): 테이블 이름, `HIDE_ADULT_CONTENT=true`, 수상작 ID.
  **수상작 ID 는 SSM `/readerboard/web/award-ids`**(String, JSON `{"GRAND_PRIZE_IDS_2026": "id,id", ...}`)에서 읽는다 — 값을 바꾼 뒤 다음 배포(머지, 급하면 비상 apply)가 함수 환경 변수에 반영한다.
  Lambda 설정(환경 변수 · 메모리 · 제한 시간)을 콘솔에서 바꾸지 않는다(다음 배포가 되돌린다). 로컬 실행은 `webapp/backend/.env`.

API Gateway(REST `33jdh3age1` `readerboard-web-api`, 스테이지 `prod`)는 API 키를 요구하고 CloudFront 가 원본 헤더 `x-api-key` 로 키 `readerboard-web` 을 붙인다 — 직접 부르면 403.
사용량 계획 `readerboard-web`(초당 10 · 순간 20 · **월 1만 건**)은 비용 상한으로 일부러 둔 값이다(넘으면 그달 API 가 429 — 추세를 보고 조정).

**워머** — Lambda `readerboard-web-warmer`(`utils/lambda_warmer.py`, 백엔드와 같이 app 배포), 스케줄 `web-warmer`(그룹 `readerboard`, 5분마다).
키 `readerboard-warmer`(사용량 계획 `readerboard-warmer`, 일 300건 — 5분 핑 288건이 다 쓴다) 값을 SSM `/readerboard/web/warmer-key` 에서 읽는다.
키를 못 읽으면 핑을 보내지 않은 채 호출은 200 으로 끝나고 오류는 CloudWatch 로그에만 남는다(워밍이 조용히 멈춰 콜드 스타트가 돌아온다).

**프론트** — S3 `readerboard-web-<계정 ID>`(data 스택 출력 `web_bucket`) + CloudFront `E1PP4QRS4HH998`:

```bash
make -C infra web     # infra/scripts/deploy_web.sh — 비상 로컬 배포. webapp/frontend/.env.production · .env 가 있는 체크아웃에서
```

순서는 `npm run build` → `dist/assets` 를 `assets/` 에 `sync --delete`(`public, max-age=31536000, immutable`) → `index.html`(`no-cache`, `text/html`) → 무효화 `/index.html`.
CD 는 `SKIP_BUILD=1` 로 `build` 잡이 만든 `dist` 를 올린다. 로컬에서는 `.env*` 가 없으면 올리기 전에 멈춘다(빈 설정으로 빌드한 화면이 바로 운영에 나가지 않게).
무효화를 `/*` 로 넓히지 않는다 — 같은 배포에 캐시된 `/api/*` 응답까지 비워 API 월 한도를 쓴다. 화면 주소는 아래 CloudFront Function 이 캐시 조회 전에 `/index.html` 로 바꾸고 `assets/*` 는 해시 이름이다.

**CloudFront 설정(2026-10-18)**
- 정액 요금제 **Free**(초과 요금 없음, 월 요청 100만 · 전송 100GB, 계속 넘으면 성능 조정 — 늘면 Pro $15). 구독은 web ACL 을 배포에 **먼저 붙인 뒤**
  `pricing-plan-manager create-subscription`(최신 boto3, CLI 2.27 에는 없음)으로 했다. Free · Pro 는 직접 만든 캐시 정책 · 원본 요청 정책을 받지 않는다 —
  `/api/*` 는 관리형 CachingOptimized(쿼리 문자열을 버림)라 API 값은 **경로로** 받는다.
- WAF web ACL `novelflow-web-plan`(us-east-1): IP당 5분 1,000건 차단(모든 경로 — `/api/` 만 고르는 조건은 Free 에 없다).
  이름은 이전 뒤에도 그대로다(바꾸려면 Free 요금제를 해지했다 다시 가입해야 한다 — DECISIONS 2026-12-08 Terraform 항목 ①). 설명도 그대로, 태그만 붙였다(DECISIONS 2026-12-09).
- 원본: 프론트 버킷은 OAC `readerboard-web` 으로 읽고(버킷 정책은 이 배포의 ARN 만 허용), `/api/*` 는 API Gateway.
- 화면 주소(확장자 없는 경로)는 CloudFront Function `readerboard-spa-rewrite`(코드 `infra/app/spa-rewrite.js`, 기본 동작, viewer-request)가 `/index.html` 로 바꾼다.
  배포 전체의 오류 응답(403/404 → `/index.html` 200)은 **쓰지 않는다** — 그러면 WAF 차단(403)과 API 404 까지 200 HTML 이 되어 막힘이 보이지 않았다.
  기본 문서 `index.html`.

**부하 테스트(2026-10-18, k6 · 서울 한 곳)** — 결과는 DECISIONS 같은 날 항목. 다시 할 때: 시험 IP 를 IP 세트로 만들어 web ACL 맨 앞에 허용 규칙으로
잠깐 넣는다(안 넣으면 5분 1,000건에서 막힌다), 끝나면 규칙과 IP 세트를 지운다. 원본 시험은 매번 다른 주소(캐시 불가)로 — API 월 한도를 쓴다.
web ACL 은 Terraform 이 관리하므로 시험 중에는 배포(머지)를 하지 않는다(손으로 넣은 규칙을 지운다).

## 재배포 체크리스트

- [ ] **백엔드 · 프론트 · 크롤러 · 파서 · Terraform 변경** → PR 을 머지하면 CD 가 배포한다. 머지 뒤 `gh run watch` 로 deploy 잡 끝까지(수집 시간이면 기다린다).
- [ ] 스코어링/집계 로직을 바꿨다면 과거 데이터와의 호환성 확인.

## 원본 HTML 레이어 (ELT)

| Lambda | 환경변수 | 값 |
|---|---|---|
| `readerboard-daily-get-novel-data` | `RAW_HTML_BUCKET` | 원본 버킷 |
| `readerboard-daily-consolidate` | `RAW_HTML_BUCKET` | 같은 버킷 |
| `readerboard-contest-2026-parser` | `RAW_HTML_BUCKET`, `CONTEST_YEAR` | |

- **비워 두면 원본 적재를 건너뜁니다** — 기존 동작 그대로라 되돌리기 수단이기도 합니다.
- 원본 버킷에는 **S3 트리거를 달지 마세요.** 자동 소비자가 없고(재파싱은 수동), 달면
  적재 Lambda가 하루 수백 번 깨어나 곧바로 건너뜁니다.
- 버킷은 **비공개 필수** — 남의 저작물(줄거리·회차 제목)과 댓글 영역이 들어갑니다.
- consolidate 는 메모리 **1769MB**(= vCPU 1개)입니다. 사용량은 약 930MB(500편 비압축 원본 368MB + 중복 제거)인데,
  1024MB 에서는 여유가 9%뿐이었고 넘치면 재실행 정책상 처음부터 다시 돕니다. 코드가 단일 스레드라 1769MB 보다
  올려도 빨라지지 않습니다. 실측(결정 2026-10-04): 1024MB 17.3초 → 1769MB 14.0초(gzip 풀기·zstd 압축이 절반, SQS 받기는 그대로).
- `data_ingestion` 의 S3 트리거에는 접미사 필터가 없어도 됩니다 — 코드가 확장자로
  거릅니다. 다만 파일명이 `YYYY-MM-DD` 가 아니면 날짜별 집계를 건너뜁니다.

형식을 바꿀 때의 순서: **`data_ingestion` 먼저**(`.jsonl` 읽기 추가) → `consolidate`(`.jsonl` 쓰기)
→ 크롤러. 반대로 하면 그날 적재가 빕니다. 한 번의 배포는 셋을 함께 올리므로, 이런 변경은 PR 을 나눠 이 순서로 머지합니다.

## 큐 purge

purge 는 Lambda 가 아니라 **상태 머신 첫 단계**(`aws-sdk:sqs:purgeQueue`)에서 하고, 곧바로
**Wait 65초**를 둡니다. purge 는 끝나는 데 최대 60초가 걸리고 그 사이 보낸 메시지를 지울 수
있습니다(AWS 문서가 60초 대기를 권장). 2026-09-11 공모전이 이 때문에 작업 599건을 잃었습니다.
근거는 DECISIONS.md 「purge 는 상태 머신에서, 60초 기다린 뒤 보낸다」.

- 상태 머신 실행 역할(`readerboard-daily-sfn`)의 인라인 정책 `pipeline` 에 큐 `readerboard-daily-details` 에 대한
  `sqs:PurgeQueue` 권한이 있어야 합니다(`infra/app/daily.tf`).
- purge 는 상태 머신 정의의 첫 단계이므로 Lambda 코드와 무관하게 상태 머신 배포로 바뀝니다. purge 를 Lambda 로 되돌리지 마세요.

## 실패 알림 (Discord 멘션 + 이메일)

**즉시 알림은 Discord**(NovelFlow 서버, 실패·ALARM 은 본인 멘션), **기록은 이메일**(SNS 토픽
`readerboard-alerts`)입니다. Gmail 앱 푸시는 필터를 걸어도 오지 않아 즉시
알림 수단에서 뺐습니다.

| 리소스 | 잡는 것 | 보내는 곳 |
|---|---|---|
| EventBridge 규칙 `readerboard-pipeline-failure` | `readerboard-` 로 시작하는 상태 머신의 `FAILED`·`TIMED_OUT`·`ABORTED` | Discord(멘션) + 이메일 |
| 알람 `readerboard-daily-no-success-26h`, `readerboard-contest-2026-no-success-26h` | `ExecutionsSucceeded` 가 26시간 연속 0 — **실행 자체가 없는 날**(스케줄 비활성·시작 실패)까지 | 이메일(알람 액션) + Discord(아래 규칙) |
| 알람 `readerboard-daily-schedule-dlq` | 스케줄러가 데일리 상태 머신을 시작하지 못해 DLQ 에 남김(그날 수집이 아예 안 돌았을 수 있음) | 이메일 + Discord |
| EventBridge 규칙 `readerboard-alarm-state` | 이름이 `readerboard-` 로 시작하는 알람 전부의 상태 변경 | Discord — ALARM 은 멘션, ALARM→OK 는 멘션 없이, 그 외(생성 직후 등)는 보내지 않음 |

### Discord 알림 Lambda `readerboard-notify`

코드 `utils/discord_notify.py`(표준 라이브러리만, 파일 하나). 역할은 모듈이 만든다
(로그 권한 + 웹훅 SSM 읽기). 웹훅은 SSM `/readerboard/discord/webhook-url`(비밀 — 커밋 금지), 멘션 대상은 SSM `/readerboard/discord/mention-user-id`.

- **알림은 카드(embed) 한 장**입니다 — 색 띠(빨강 실패 · 주황 확인 필요 · 파랑 참고 · 초록 해제 · 회색 시험), 제목
  `파이프라인 · 날짜 · 무슨 일`, 쉬운 말 설명, 원문 오류(인용), `👉 해야 할 일`. 파이프라인이 보내는 알림은
  `{"notice": {"level", "pipeline", "date", "title", "lines", "fields", "errors", "action", "test", "run"}, "mention"}` 형식이고
  (필드 설명은 `utils/discord_notify.py` 머리말), 실패·알람 이벤트도 Lambda 가 같은 카드로 바꿉니다. 오류 이름별 설명과
  해야 할 일은 `ERROR_HELP`·`DEFAULT_ACTION`·`ALARMS` 에 있습니다 — 새 오류·알람을 만들면 여기도 한 줄 더하세요.
- **시험 실행(입력에 `dry_run`·`test_mode`)은 회색 카드 + 🧪 표시**입니다. 결과 알림은 "실제로는 아무것도 저장하지 않았습니다"를 먼저 쓰고
  멘션하지 않지만, **시험 실행의 실패는 운영과 똑같이 멘션합니다** — 운영도 같은 코드를 쓰므로 같은 오류가 납니다.
- **배포 순서: 알림 Lambda 먼저.** 새 Lambda 는 옛 형식(`content`)도 받지만, 옛 Lambda 는 새 형식(`notice`)을 `Unsupported event` 로
  버립니다. 비동기 호출이라 어디에도 실패가 남지 않습니다(성인작 0편 멘션 포함). 알림 Lambda 를 되돌릴 때도 같은 이유로 조심하세요.
- **자동화 메시지(CI/CD 등)도 이 Lambda 로 보냅니다.** 입구를 하나로 모읍니다. 텍스트(`content`)도 그대로 받습니다.

      aws lambda invoke --function-name readerboard-notify --cli-binary-format raw-in-base64-out \
        --payload '{"content":"배포 완료: crawler 1.5.0","mention":false}' /dev/stdout

  멘션이 필요한 일에만 `"mention": true`. 채널을 멘션 알림만 받도록 해 두었으므로 멘션을 남발하면
  실패 알림의 신호가 흐려집니다.
- 멘션은 `allowed_mentions` 로 지정 사용자 한 명만 허용 — 원인 문자열에 `@everyone` 이 섞여도 무시됩니다.
- 웹훅은 SSM `/readerboard/discord/webhook-url` 에서 바꾸고, 컨테이너마다 값을 캐시하므로 함수의 다음 콜드 스타트부터 적용됩니다. 로그(365일 보존)에는 URL 을 남기지 않습니다.

- 규칙이 토픽에 게시하려면 토픽 정책의 `PipelineFailureRule` 문장이 필요합니다(이 규칙 ARN 으로 한정).
- **실패 이벤트만으로는 부족합니다.** 실행이 시작되지 않으면 실패 이벤트도 없습니다 — 성공 부재 알람이 그 빈틈을 덮습니다.
- 규칙은 이름 접두 `readerboard-`(상태 머신 · 알람)로 잡습니다. 새 상태 머신 · 알람도 이 접두면 자동으로 걸리고, 접두 밖 이름은 **조용히 감시에서 빠집니다.** 알람의 차원(상태 머신 이름)을 바꿀 때도 같이 맞추세요.
- 알림 경로 점검: Fail 상태 하나짜리 임시 상태 머신을 만들어 규칙 패턴에 잠시 넣고 실행 → 메일 확인 → 되돌리고 삭제.
  운영 상태 머신으로 시험하지 마세요(큐를 purge 합니다).

## 설정 / 시크릿

> AWS 리소스 이름은 모두 `readerboard-*` 입니다(예외: WAF ACL `novelflow-web-plan`, 옛 로그 그룹 — 아래 「옛 리소스 정리」). 값은 코드 · Terraform 에 두지 않고 SSM 에 둡니다(값은 문서에 적지 않는다).

| SSM 매개변수 | 쓰임 |
|---|---|
| `/readerboard/novelpia/id` · `/readerboard/novelpia/password` | 노벨피아 로그인(데일리 get-ranking) |
| `/readerboard/daily/auth-cookies` (SecureString) | 로그인 쿠키 — get-ranking 이 쓰고 버전만 상태 머신으로 넘긴다 |
| `/readerboard/discord/webhook-url` · `/readerboard/discord/mention-user-id` | 알림 웹훅 · 멘션 대상 |
| `/readerboard/alerts/email` | 이메일 알림 주소(SNS 구독) |
| `/readerboard/algolia/admin-key` · `/readerboard/algolia/usage-key` | 색인 갱신(쓰기 키) · 사용량 조회 키 |
| `/readerboard/web/award-ids` · `/readerboard/web/warmer-key` | 수상작 ID(JSON) · 워머 API 키 |

- **값 갱신:** `aws ssm put-parameter --name <이름> --type <String|SecureString> --overwrite --value ...`(값은 셸 기록에 남기지 않게 파일 · 표준입력으로). 함수는 컨테이너마다 값을 캐시하므로 다음 콜드 스타트부터 적용된다.
  환경 변수로 들어가는 값(`mention-user-id`, `alerts/email`, `award-ids`)은 Terraform 이 plan 때 읽으므로 다음 배포(머지)가 반영한다.
- 매개변수 자체는 Terraform 이 만들지 않는다(값을 상태 파일에 두지 않으려는 것). 새 매개변수가 필요하면 만든 뒤 이 표에 더하고 권한은 `infra/` 에서 준다.
- 백엔드 수상작 ID: 운영은 SSM `/readerboard/web/award-ids`(위 「웹」), 로컬은 환경변수(`webapp/backend/.env.example` 참고).
- 프론트: `VITE_API_BASE_URL`, Algolia 키 (`webapp/frontend/.env.example` 참고).

## 옛 리소스 정리 (2026-12-16)

Terraform 이전이 끝나(전환 2026-12-09, 7일 E2E 통과) 옛 리소스를 `infra/scripts/retire_legacy.py --execute` 로 지웠다(135건). 결정은 DECISIONS 2026-12-16.

- 옛 테이블 4개의 마지막 백업 `final-2026-12-16`(약 1.2GB)이 남아 있다 — **2027-01-15 이후 삭제**한다(`aws dynamodb delete-backup`).
- 옛 로그 그룹 25개는 조사용으로 남기고 보존 365일을 걸어 두었다(스스로 만료된다). WAF ACL `novelflow-web-plan` 과 그 지표 이름도 옛 이름 그대로다(위 「웹」).
- 관리자 IAM 사용자는 `readerboard-admin`(옛 `NP-Trend`)이다.
- 옛 배포 스크립트(`contests/2026/deploy.sh` · `scripts/setup_episode_history.sh`)는 지웠다. 이전 도구(`infra/scripts/migrate_tables.py` · `copy_params.py` · `retire_legacy.py`)는 기록으로만 남아 있고 다시 돌리지 않는다.

## 연재 기록 (`readerboard-episode-history`)

작품별 회차 업로드 이력(설계 `docs/superpowers/specs/2026-10-05-episode-upload-history-design.md`). 키 `NovelId`, 데일리·2026 공모전 공용.
- 테이블(`readerboard-episode-history` · `readerboard-episode-checks`)과 권한은 Terraform(data · app 스택)이 만든다.
- 백필: `python scripts/backfill_episode_history.py`(로컬, 결과 `review/episode-history/<날짜>/`) → `python scripts/load_episode_history.py --src … --dry-run` → 실제 적재.
  2026-10-05 백필 6,401편(데일리 3,693 · 2026 공모전 2,708, 2025 제외)을 적재했다. 목록 원본은 원본 버킷 `episode-history/backfill-2026-10-05/`.
- 증분: 데일리 get-novel-data(`crawler-v1.7.0`~)가 순위권 작품을, 2026 파서(`contest2026-v1.1.0`~)가 전 작품을 수집 때마다 마지막 확인일까지 받아 병합한다.
  데일리가 잔류율 밖으로 더 받은 목록 쪽은 SQS 에 싣지 않고 원본 버킷 `episode-history/{date}/{id}.json.gz` 에 둔다. 공모전은 원본 묶음에 들어간다.
  기록 실패는 수집을 막지 않는다 — 로그 `Updated episode history` / `Failed to update episode history`(데일리), 묶음 로그의 `history`(공모전).
- 화면: 백엔드 `GET /api/uploads/{id}?start&end[&asof&source=daily|contest]`. `asof` 를 주면 그날 수집이 받을 수 있는 끝(데일리 D 23:59:59,
  공모전 D+1 03:00 KST) 뒤에 처음 본 회차는 빼서 행 펼침 값이 고정된다. 칸: 올린 날 · 쉰 날 · 미정(본 시각이 든 날에 아직 안 보임) ·
  빈칸(첫 회차 앞) · 모름 — DECISIONS 2026-10-05 「연재 줄의 칸과 요약」(웹 브랜치).
- 감시: `python scripts/report_episode_events.py [--days 7]` — 사라진 회차·늦은 등장·다 받지 못한 기록 수(읽기만).

## 태그 랭킹 점수 합 (하루 판정, 2026-10-06)

태그 랭킹의 인기 점수 = 랭킹 점수 점유율. 적재가 `STATS#{date}`(데일리)·`DAILY_TAG_STATS#{date}`(2026 공모전)에 `TagScoreSum`·`ScoreTotal`·`RankedTotal` 을 싣는다.
- 소급: `python scripts/backfill_tag_score_sum.py --source daily|contest2026 [--since YYYY-MM-DD] --dry-run` → 실제. 저장된 `TagCounts` 와 다시 센 값이 다르면 그 날짜를 건너뛰고 알린다
  (2026-04-13 이전 STATS 는 1편 태그를 지우기 전이라 가지치기 전 숫자와 견준다). 2026-10-06 데일리 649일 · 공모전 5일 소급(불일치 0).
- 구역 규칙 측정: `python scripts/measure_tag_zones.py --source daily|contest2026 [--days 14]`(쓰기 없음).

## 스케줄 (EventBridge, KST)

- 데일리 랭킹 파이프라인: 매일 21:00(스케줄러 그룹 `readerboard` 의 `daily`, 상태 머신 `readerboard-daily`) — 스케줄 입력 `{"target_novel_count": 500, "scheduled": true}`. `scheduled` 가 있는 실행만
  `RUN_LOCK#<KST 날짜>`(`readerboard-daily-ranks`, Date=`LOCK`)를 잡아 중복 전달을 건너뛴다. **손으로 다시 돌릴 때는 `scheduled` 를 빼면 된다**(잠금 없음).
  실패하면 상태 머신이 60초 뒤 purge 부터 **한 번 자동 재실행**한다(복구하면 멘션 없는 알림). **21:15 KST 이후 시작하는 시도는
  `LateRunRefused` 로 거절**된다 — 그 뒤엔 그날을 다시 받을 수 없다(결정 2026-10-04). 시험은 `{"test_mode": true}`(목록만 받고 쓰기·purge·잠금 없음),
  재시도 경로 시험은 여기에 `"fail_first_attempt": true`.
  로그인 쿠키는 get-ranking 이 SSM SecureString `/readerboard/daily/auth-cookies` 에 쓰고 버전만 넘긴다 — 크롤러 zip 과 두 상태 머신
  (`readerboard-daily` · `readerboard-daily-details`)은 함께 바꿔야 한다(필드 `auth_cookies_version`).
- 2025 공모전 파이프라인: 매일 14:00 이었다 — **2026-10-12 수집 종료**, 그 스케줄 · Lambda · 상태 머신 · 큐는 2026-12-16 에 지웠다. 데이터(`readerboard-contest-2025` 테이블)·화면은 그대로 남는다.
- 2026 공모전(상태 머신 `readerboard-contest-2026`, 스케줄은 그룹 `readerboard` 안):
  - 준비 실행 `contest-2026-prep`: 매일 11:30·23:30 — 수집기 Lambda 직접 호출(`mode: prep`). 새 번호 훑기 + 재확인(짝수 번호 = 오전, 홀수 = 밤) + 새 작가의 다른 작품.
    **예선 마감(10/29 23:59) 뒤 꺼 두었다(2026-10-30, `--state DISABLED`)** — 새 참가작이 없다. 다시 켜려면 `infra/app/contest2026.tf` 의 `state` 를 `ENABLED` 로 바꾸는 PR(콘솔에서 켜면 다음 배포가 다시 끈다).
  - 본 수집 `contest-2026-daily`: 매일 00:00 → 상태 머신 `readerboard-contest-2026`(기록 날짜 = 실행 시작 − 12시간). 날짜 잠금 `RUN_LOCK#{date}` 로 중복 전달을 건너뛴다.
    **2026-10-31 00:00 부터 입력 `{"skip_discovery": true}`** — 번호 훑기 없이 10/30 00:00 실행이 쓴 목록(5,439편)만 받는다. 노벨피아 표시 수와 견주지도 않는다.
  - **수집은 공모전 일정에 맞춰 사람이 끝낸다**(약 1년 가정) — 스케줄에 종료일을 걸지 않는다. 끝낼 때는 아래 「공모전 수집 종료」.
  - SQS 판은 2026-10-04 삭제했다(DMap 판만 남음).
  - **하루의 값은 자정 값이다(결정 2026-10-04).** 실패하면 60초 뒤 한 번 자동 재실행한다. 노벨피아에서 다시 받는 시도는
    D+1 00:00 + 30분 안(자정 5분 전 이후)에 시작해야 하고, 벗어나면 `LateRefetchRefused` 로 거절된다. 수동 `{"target_date": "YYYY-MM-DD"}` 도 같다.
  - 첫 시도의 실패 상태(오류·어디까지 했나)는 상태 버킷 `runs/{date}/{실행 이름}/attempt-errors/` 에 남고 적재·실패 알림에 요약된다.
  - **받기는 끝났는데 적재가 실패한 날**: 원본 재계산 `{"reprocess": true, "target_date": "YYYY-MM-DD"}`(마감 없음). 먼저 `"dry_run": true` 로
    운영 행과 견준다. 원본에 없는 작품이 자정 기대 목록의 2%를 넘으면 `ReprocessIncomplete` — 확인했으면 `"accept_partial": true`.
    장부는 `failures/{date}-reprocess.json`. 2026-10-04 이전 원본에는 회차 조회수가 없어 잔류율이 비어 나온다.
  - **2026-12-09 버킷 복사의 영향:** 복사가 12-09 이전 객체의 S3 `LastModified` 를 복사 시각으로 되돌렸다. ① 2026-10-02 이전 원본 줄에는 `crawled_at` 이 없어
    그 날짜들의 `reprocess` 는 `ReprocessIncomplete` 로 멈춘다 — 조용히 틀린 값을 쓰지 않고 크게 멈추는 쪽이다. ② 자정 실행 선택(`_midnight_reference`)에 후보가 여럿이던
    8개 날짜(10-02 · 03 · 04 · 05 · 07 · 08 · 11 · 29)는 원래 고른 값과 같게 고르는 것을 실측으로 확인했다(2026-12-16).
  - 그림자 실행(쓰기 없음): `{"skip_discovery": true, "raw": false, "dry_run": true, "target_date": "YYYY-MM-DD"}`, 재실행 경로 시험은 `"fail_first_attempt": true` 추가.
  - 매일의 결과·결손 장부: 상태 버킷 `failures/{date}.json`. 결손이 있으면 Discord 로 멘션 없는 경고, 실패는 멘션.

## 알람 (CloudWatch → 이메일 + Discord `readerboard-alarm-state`)

| 알람 | 무엇을 잡나 |
|---|---|
| `readerboard-daily-no-success-26h` / `readerboard-contest-2026-no-success-26h` (2025 것은 수집 종료와 함께 2026-10-12 삭제) | 하루 넘게 성공한 실행이 없음 — 실행 자체가 시작되지 않은 날까지. 시험 실행의 성공도 성공으로 센다 |
| `readerboard-daily-schedule-dlq` | 데일리 예약 실행이 시작되지 못해 스케줄러 DLQ 에 남음 |
| `readerboard-contest-2026-collector-errors` | 2026 ID 수집기(준비 실행·자정) 오류 — 2026-10-30 부터 수집기가 돌지 않아 '데이터 부족'이 정상 |
| `readerboard-daily-ingest-errors` | 데일리 적재 Lambda 오류 — S3 트리거(비동기)는 2번 재시도 뒤 조용히 버리고, 상태 머신은 이미 성공이라 실패 알림이 없다 |

`readerboard-alarm-state` 규칙은 이름 접두 `readerboard-` 로 알람을 잡으므로(2026-12-09) 알람을 더해도 규칙을 고칠 일이 없다 — 이름만 접두를 지킨다.
데일리 성인작 0편 경고는 알람이 아니라 consolidate 가 알림 Lambda 를 직접 부른다.

## 제시간 감시 (`readerboard-deadline-watch`, 2026-12-11)

데일리 21:10 · 2026 공모전 00:30(KST)에 그 밤 실행이 끝났는지 보고, 끝나지 않았으면 Discord 로 **멘션**한다(`utils/deadline_watch.py`,
예약 `deadline-daily` · `deadline-contest-2026`). 진행 중이면 시작 시각 · 경과 · 지금 단계(공모전은 다시 받기 라운드와 남은 작품 수)를,
실패 · 시작 안 됨이면 그 사실을 싣는다. 끝났으면 보내지 않는다. 중복 실행이라 건너뛴 실행 · 시험 실행 · 마감 한 시간 전보다 먼저 시작한 실행은 세지 않는다.
손으로 확인: `aws lambda invoke --function-name readerboard-deadline-watch --payload '{"pipeline":"daily"}' --cli-binary-format raw-in-base64-out out.json`
(끝난 밤이면 `notified: false`, 아니면 실제로 멘션이 간다).

## 사용 한도 감시 (`readerboard-usage-watch`, 2026-10-18)

매일 09:30 KST 에 이번 달 AWS 지출(예산 계산값 · 월말 예상)과 정해진 한도들의 사용량을 Discord 로 보낸다(`utils/usage_watch.py`,
스케줄 `usage-watch`(그룹 `readerboard`), 웹훅은 SSM `/readerboard/discord/webhook-url`). 한도의 50% · 80% · 100% 나 월말 전망이 한도를 넘으면 카드 색이 바뀐다(100% 는 멘션).
감시 자체가 비용을 만들지 않게 무료 호출만 쓴다 — Cost Explorer(요청당 $0.01) 대신 Budgets, GetMetricData 대신 GetMetricStatistics.

| 무엇 | 한도 | 넘으면 |
|---|---|---|
| API Gateway 사용량 계획 | 월 1만 건 | 그달 API 429(사이트 데이터 멈춤) |
| CloudFront Free 요금제 | 월 요청 100만 · 전송 100GB | 요금 없음, 계속 넘으면 성능 조정 |
| Algolia 무료 요금제 | 검색 요청 월 1만 · 레코드 5만(2026-08 축소) | 검색이 멈출 수 있음 |
| AWS 프리 티어(전망 80%+) | 항목별 | 소액 청구 — 참고로만 싣고 이것만으로 알리지 않음(Step Functions 는 매달 넘음) |

Algolia 는 사용량 조회 권한(usage ACL) 키가 SSM `/readerboard/algolia/usage-key`(SecureString)에 있어야 잰다 — 색인 갱신 Lambda 의
`ALGOLIA_ADMIN_API_KEY` 는 이름과 달리 쓰기 키라 그 권한도, 키를 만들 권한도 없다. Algolia 대시보드에서 usage 만 가진 키를 만들어 넣는다.
예산: `readerboard-monthly`($5) — 전망 80%, 실제 80% · 100% · 400%($20) 이메일.

## 공모전 수집 종료 (1년 원칙, 결정 2026-10-12)

공모전 데이터는 **약 1년(그 공모전 일정)** 만 받는다 — 매년 새 공모전이 열리고, 끝난 공모전을 계속 받으면 쌓이기만 한다. 일정이 미리
정해지지 않아 종료일을 걸지 않고, 끝낼 때 사람이 한다:

1. 스케줄을 끈다 — `aws scheduler update-schedule ... --state DISABLED`(2026 은 `contest-2026-daily`·`contest-2026-prep` 둘 다 — `infra/app/contest2026.tf` 의 `state` 를 `DISABLED` 로 바꾸는 PR. 콘솔에서 끄면 다음 배포가 다시 켠다).
2. 그 공모전의 **성공 부재 알람을 지운다** — 남겨 두면 마지막 실행 26시간 뒤 ALARM 이 되어 Discord 멘션·이메일이 간다.
   2026 은 `readerboard-contest-2026-no-success-26h`, `readerboard-contest-2026-collector-errors`(`contest2026.tf` 에서 지우는 PR).
3. 제시간 감시의 그 공모전 마감 알림을 뺀다 — 남겨 두면 매일 00:30 에 '시작되지 않음' 멘션이 간다. 2026 은 `infra/app/notify.tf`
   `aws_scheduler_schedule.deadline_watch` 의 `contest-2026` 항목을 지우는 PR.
4. Lambda·상태 머신·큐는 지우지 않아도 돈이 들지 않는다(실행이 없으면 0). 데이터와 화면은 그대로 둔다.

## 데이터 수집 안내 페이지의 수치

`webapp/frontend/src/pages/DataCollectionPage.tsx`.

**매일 바뀌는 값은 하드코딩하지 않습니다.** 수집 기간·수집일 수·결손일과 그 날짜는
페이지가 열릴 때 `/api/dates`에서 계산합니다. 이전 판이 "최대 1시간 지연", "약 38만 개"
같은 틀린 값을 오래 달고 있었던 이유는 문장이 나빠서가 아니라 **사람이 갱신해야 하는
구조였기 때문**입니다. 새 수치를 넣고 싶어지면 먼저 API에서 뽑을 수 있는지 보세요.

남아 있는 하드코딩 값은 잘 안 바뀌는 것들뿐입니다. 아래를 바꿨다면 페이지도 고치세요.

| 페이지의 서술 | 바뀌는 계기 |
|---|---|
| `COLLECTION_START = '2024-12-23'` | 없음(수집 시작일) |
| 매일 21:00 / 14:00 KST | EventBridge 스케줄 변경 |
| 500건 · 2025-07-20까지 300건 | 크롤러 수집 범위 변경 |
| 500건을 다 읽는 데 2분 남짓 | Step Functions 실행 시간이 눈에 띄게 달라졌을 때 |
| 공모전 4,719건 · 2025-10-02 시작 | 2026 공모전 파이프라인 추가 시 |
| 다시 받기 3번 · 자리표시 2% · 조회수 감소 10건(1건부터 경고) | `crawler/app.py` PAGE_ATTEMPTS · `consolidate_data.py` 품질 게이트 상수 변경 |
| 동시 20건 · 재시도 5회 · 월 0.5달러 | 워크플로 동시성/재시도 설정, 요금 변화 |
| 2026-04-13 이전엔 상위권 집중도 없음 | 없음(집계 도입일) |

스케줄이 고정인지 확인:

    aws scheduler get-schedule --name daily --group-name readerboard \
      --query '{Expr:ScheduleExpression,TZ:ScheduleExpressionTimezone,Window:FlexibleTimeWindow}'

`FlexibleTimeWindow.Mode`가 `OFF`여야 "고정 스케줄이라 실행 시각이 흔들리지 않습니다"가
성립합니다. 유연 실행 창을 켜면 그 문장을 지우세요.

실행 시간 분포:

    export AWS_DEFAULT_REGION=ap-northeast-2
    arn=$(aws stepfunctions list-state-machines \
      --query "stateMachines[?name=='readerboard-daily'].stateMachineArn" --output text)
    # 공모전: readerboard-contest-2026
    aws stepfunctions list-executions --state-machine-arn "$arn" --max-items 40 \
      --query 'executions[].{S:status,Start:startDate,Stop:stopDate}' --output json

### 하지 말 것

- **작품 ID 최댓값을 "노벨피아 전체 작품 수"로 환산하지 마세요.** 관측된 것은 랭킹에 오른
  작품 중 최댓값이고, 발급 총수의 하한일 뿐입니다.
- **결손일의 사유를 추정해 적지 마세요.** 남아 있는 것은 날짜뿐입니다. 그럴듯한 사유를
  붙이는 순간 페이지의 다른 실측치도 같은 무게로 의심받습니다. 페이지도 "이유는 적지
  않습니다"라고 밝히고 있으니, 사유를 넣으려면 그 문장부터 고쳐야 합니다.
- **성공률 구간 경계에 "무엇을 고쳐서"라는 인과를 붙이지 마세요.** 측정된 것은 날짜와
  비율뿐입니다.
- **"어제 기준", "최근" 같은 상대 표현을 쓰지 마세요.** 정적 빌드물이라 배포 다음 날부터
  거짓이 됩니다. 매일 바뀌는 값이라면 문장이 아니라 API에서 가져오세요.
