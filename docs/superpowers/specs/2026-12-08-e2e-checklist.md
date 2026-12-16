# Readerboard Terraform 이전 E2E 체크리스트

2026-12-08 · 계획 Task 4b. 그림자 운영(옛 · 새 동시 수집)은 하지 않는다(DECISIONS 2026-12-08 「인프라를 Terraform 으로 정의한다」 ⑥).
전환 뒤 새 파이프라인으로만 돌리고, 그 결과가 옛 시스템에서 기대하던 **형식 · 내용**과 맞는지를 이 목록으로 본다.

- 라이브 수집 값(조회수 등)은 초 단위로 변해 **값은 비교하지 않는다**. 같아야 하는 것은 형식(필드 · 타입 · 개수 · 특수 항목 유무)과
  값이 바뀔 수 없는 것(고정한 지난 날짜의 웹 API 응답 본문 sha256)뿐이다.
- 기준값: [`e2e-baseline/2026-12-08.json`](e2e-baseline/2026-12-08.json) — 운영(old)에서 데일리 2026-12-08 · 공모전 2026-12-07 로 떴다
  (22:4x KST 에 처음 뜨고, 2025 쇼케이스를 해시에서 뺀 뒤 23:00 KST 에 같은 날짜로 다시 뜸).
- 확인한 것: 같은 날짜로 다시 떠서 `compare` 차이 0(바이트까지 같음) — 스크립트가 결정적이다. 앞선 날짜(12-07/12-06, 12-05/12-04)로 떠서 기준값과 차이 0 —
  데일리 · 공모전 절의 **모양 · 개수**는 날마다 흔들리지 않는다.
- 아직 확인하지 않은 것: 모든 스냅샷을 2026-12-08 밤에 떴으므로, 하루치 새 데이터가 들어온 뒤에도 **지난 날짜 해시**와 최신 엔드포인트의 모양이 그대로인지는
  보지 않았다 → 「언제」의 「기준값 다음 날」.

## 도구 — `scripts/e2e_shape.py`

```bash
python scripts/e2e_shape.py snapshot --target old|mixed|new [--daily-date D] [--contest-date D] --out FILE
python scripts/e2e_shape.py compare BASE CURRENT      # 차이 줄을 찍고 exit 1, 없으면 '차이 없음' · exit 0
```

- `--target`: `old` = 지금 배포 이름, `new` = 설계 「이름 규칙」, `mixed` = 2단계(웹 전환 뒤 ~ 파이프라인 전환 전 — 테이블 · 버킷은 옛 것, 웹 API 만 `readerboard-web-api`).
- 날짜를 주지 않으면 가장 최근에 끝난 날(데일리 `AVAILABLE_DATES`, 공모전 `CONTEST_AVAILABLE_DATES` 의 마지막 날).
- 읽기만 한다: S3 목록 4 · GetObject 1, DynamoDB Query(날짜 색인) · GetItem · BatchGetItem 1(전체 Scan 없음), 웹 API Lambda 직접 호출 26(API Gateway 이벤트, GET).
  운영 API(CloudFront · API Gateway) 사용량을 쓰지 않는다. 한 번에 10초 안팎.
- 기록 파일에는 값이 없다: 필드 경로 · 타입 · 개수 · 있음/없음 · sha256, 계정 ID 는 `<acct>`. 태그 이름 · 날짜 · 작품 번호가 키인 지도는 `.*` 로 접는다.
- 기록하는 것

| 절 | 키 | 내용 |
|---|---|---|
| 데일리 | `daily.jsonl` | 데일리 버킷 `{날짜}.jsonl` 줄 수와 줄의 모양(없으면 null) |
| | `daily.raw_bundle` | 원본 버킷 `raw/{날짜}.jsonl.zst` 있음 |
| | `daily.table` | 테이블 `DateRankIndex` 의 그날 항목 수와 모양 |
| | `daily.special` | `STATS#` · `RSNAP#` · `RUN_LOCK#`(Date=LOCK) · `AVAILABLE_DATES` · `ADULT_BLOCKLIST` 의 모양(없으면 null) |
| | `daily.available_dates_has_date` · `daily.episode_history_updated` | `AVAILABLE_DATES` 에 그날, 그날 순위 앞 100편 중 연재 기록 `CheckedAt` 이 그날 이후인 것이 있음 |
| 2026 공모전 | `contest2026.table` · `.special` | `DateViewIndex` 의 그날 항목 수 · 모양, `DAILY_TAG_STATS#` · `TAG_STATS#` · `RUN_LOCK#` · `CONTEST_AVAILABLE_DATES` |
| | `.state_runs` · `.raw` · `.available_dates_has_date` | 상태 버킷 `runs/{날짜}/`, 원본 버킷 `contest/2026/{날짜}/` 있음, 날짜 목록에 그날 |
| 웹 | `web.<경로 틀>` | 엔드포인트 26개의 상태 코드 · 응답 모양, 고정한 지난 날짜(데일리 · 2026 `2026-12-01`, 2025 `2026-10-01`) 응답 13개는 본문 sha256 |

웹 엔드포인트는 `webapp/backend/api/main.py` 의 GET 전부(2025 공모전은 목록 · 태그 · 날짜 · 쇼케이스만)이고 표는 스크립트의 `WEB`.
작품 번호는 박지 않고 지난 날짜 응답에서 고른다(`{nid}` = 2026-12-01 데일리 1위 중 보이는 작품, `{cid}` = 그날 공모전 조회수 1위).
sha256 은 키 순서와 **행(dict) 목록의 순서**를 보지 않는다 — 같은 조회수 작품의 순서는 색인 내부 순서라 테이블을 새로 가져오면 바뀔 수 있고 행마다 순위 값이 있다. 값 목록(날짜 배열 · 병렬 배열)의 순서는 본다.

## 언제

| 때 | 할 일 | 절 |
|---|---|---|
| 기준값(2026-12-08, 끝남) | `snapshot --target old` → `e2e-baseline/2026-12-08.json` 커밋, 같은 날짜로 다시 떠서 차이 0 | 전부 |
| 기준값 다음 날(2026-12-09 21:10 KST 이후 — 하루 지난 뒤 안정성 확인이며 2단계 apply 의 선행 조건은 아니다. 2026-12-09 에 확인 끝: 공모전 8일치 동일, 데일리는 조건부 필드 `SerialStatus` · `Badges[]` · `RetentionFetchError` 만 다름) | `snapshot --target old --out <스크래치>/2026-12-09.json`(기본 날짜 — 출력 줄이 데일리 2026-12-09 · 공모전 2026-12-08 인지 본다. 데일리가 12-08 이면 적재가 아직 안 끝난 것이니 몇 분 뒤 다시) → `compare` 기준값 차이 0. 하루치 새 데이터가 지난 날짜 해시를 바꾸지 않음을 이것으로 처음 본다. 차이가 나면 그 엔드포인트가 최신 데이터를 읽는지 코드에서 보고 해시에서 빼거나(기준값을 다시 뜸) 「차이 읽는 법」대로 가른다 | 웹 |
| 1단계 apply 뒤(Task 7) | 수동 확인 | 알림 · 감시, 보안 |
| 2단계 10a · 10b apply 뒤 | 옛 함수가 살아 있는 동안 `snapshot --target old`(old-now) 와 `snapshot --target mixed`(mixed-now) 를 잇달아 떠서 `compare old-now mixed-now` 차이 0(같은 테이블을 옛 · 새 함수가 읽음 — 차이면 새 함수 쪽 문제), 그리고 `compare` 기준값 차이 0(여기만 차이면 기준값 쪽 변화 — 「기준값을 다시 뜨는 경우」). 수동 확인 | 웹, 보안 |
| 리허설(Task 15) | `snapshot --target old` → 기준값 차이 0(기준값이 아직 유효한지), `snapshot --target new --daily-date <오늘> --contest-date <어제>` → 기준값과 데일리 · 공모전 절이 같음 | 데일리, 공모전 |
| 전환일(Task 16) | Step 1(옛 스케줄을 끄기 전) `snapshot --target old`(cut-old), 가져오기 뒤 같은 날짜로 `snapshot --target new`(cut-new) → `compare cut-old cut-new` **차이 0**(같은 데이터라 최신 엔드포인트까지 같다), `compare` 기준값 차이 0, 수동 확인 | 전부 |
| 전환 뒤 7일 매일(01:00 이후) | `snapshot --target new` → `compare` 기준값 차이 0. 새 파이프라인이 쓴 날의 데일리 · 공모전 · 웹 | 전부 |

## 데일리

| 무엇 | 어떻게 | 기대 | 언제 |
|---|---|---|---|
| 결과 파일 | `daily.jsonl` | 500줄, 모양이 기준값과 같음 | 리허설 · 전환일 · 7일 |
| 원본 묶음 | `daily.raw_bundle` | true(새 원본 버킷에 그날 `raw/` 묶음) | 리허설 · 7일 |
| 테이블 적재(S3 알림 → 적재 Lambda) | `daily.table` | 500, 모양 같음 | 리허설 · 전환일 · 7일 |
| 특수 항목 | `daily.special` | 다섯 개 모두 있고 모양 같음. `RUN_LOCK#` 은 예약 실행(`scheduled: true`)만 잡으므로 손으로 돌린 날은 null 이 정상 — 7일 동안은 예약 실행이라 있어야 한다 | 리허설 · 7일 |
| 날짜 목록 · 연재 기록 | `available_dates_has_date` · `episode_history_updated` | 둘 다 true. 연재 기록이 false 면 크롤러가 옛 테이블에 쓰고 있다(`EPISODE_HISTORY_TABLE`) | 리허설 · 7일 |
| 검색 동기화(스트림 → Algolia) | CloudWatch `readerboard-search-sync` Errors 합 · `aws sqs get-queue-attributes --queue-url <readerboard-search-sync-dlq> --attribute-names ApproximateNumberOfMessages` | 오류 0 · DLQ 0. Algolia 레코드는 제목 · 작가뿐이라 화면 검색 한 번으로 새 작품이 나오는지만 본다 | 리허설 · 7일 |
| 늦은 재실행 거절(수동) | **21:15 KST 이후(그날 실행 SUCCEEDED 확인 뒤) ~ 23:30 KST, 같은 날짜 안에서만** `aws stepfunctions start-execution --state-machine-arn <readerboard-daily> --input '{}'`. **21:15 전에는 돌리지 않는다** — 예약 실행은 보통 21:05 쯤 끝나는데, 그 뒤 21:15 전에 시작하면 마감 검사(AttemptGate)를 통과해 잠금 없는 실제 수집이 된다. 기록 날짜는 실행 시작의 KST 날짜라 그날 21:15 마감 검사가 purge · 받기 전에 끊는다(`scheduled` 가 없어 잠금도 잡지 않는다). **자정을 넘겨 돌리지 않는다** — 날짜가 다음 날로 바뀌고 그날 21:15 전이라 거절되지 않으며, 잠금 없는 실제 수집이 돌아 낮 순위 행이 그 날짜로 쓰인다. 21:00 실행이 덮어써도 저녁 500위에 없는 행은 남아 그날 항목이 500을 넘는다. 23:30 은 자정 · 공모전 수집 창(23:55~)과 떨어지려는 여유 | 실행 FAILED, 오류 `LateRunRefused`, S3 · 테이블 쓰기 없음. 실패 알림이 Discord(멘션) · 이메일로 한 건 온다(알림 · 감시 절의 실제 경로 확인을 겸함) | 전환 뒤 첫 주 중 한 번 |

## 2026 공모전

| 무엇 | 어떻게 | 기대 | 언제 |
|---|---|---|---|
| 그날 항목 | `contest2026.table` | 5,439(자정 실행은 `skip_discovery` 로 목록 고정 — 바뀌었으면 수집기 목록이 바뀐 것인지 먼저 본다), 모양 같음 | 리허설(`reprocess`) · 7일 |
| 특수 항목 | `contest2026.special` | `DAILY_TAG_STATS#` · `TAG_STATS#` · `RUN_LOCK#` · `CONTEST_AVAILABLE_DATES` 모두 있고 모양 같음(`RUN_LOCK#` 은 리허설 `reprocess` 가 잡지 않으므로 그날은 옛 테이블에서 옮긴 것) | 리허설 · 7일 |
| 상태 · 원본 | `state_runs` · `raw` · `available_dates_has_date` | 모두 true(새 상태 버킷 `runs/<날짜>/`, 새 원본 버킷 `contest/2026/<날짜>/`) | 7일 |
| 늦은 재실행 거절(수동, 선택) | **01:00~23:30 KST 사이에만**, `target_date` 를 실행하는 날(KST)의 **하루 전**으로 `start-execution --state-machine-arn <readerboard-contest-2026> --input '{"target_date": "<실행일 − 1>"}'`. 그 날짜의 마감(실행일 00:30)이 지났으므로 시도 시작의 마감 확인(`check_refetch_allowed`)이 ID 수집 · 받기 전에 끊는다(`target_date` 실행은 잠금을 잡지 않는다). **창 밖에서는 실제 수집이 된다** — 00:00~00:30 에 `<실행일 − 1>` 을 주면 마감 전이라 받아 자정 값을 덮어쓰고, 23:55 이후 `<실행일>` 을 주면 그 날짜의 수집 창(전날 23:55 ~ 다음 날 00:30)이 열려 받는다 | 실행 FAILED, `LateRefetchRefused`, 쓰기 없음, 실패 알림 한 건 | 전환 뒤 첫 주 중 한 번 |

## 웹

| 무엇 | 어떻게 | 기대 | 언제 |
|---|---|---|---|
| 엔드포인트 26개 상태 · 모양 | `web.*.status` · `.shape` | 모두 200, 모양 같음 | 10a · 10b · 전환일 · 7일 |
| 지난 날짜 응답(데이터를 그대로 옮김) | `web.*.sha256`(13개) | 기준값과 같음. 수상작 ID(`/readerboard/web/award-ids`) 복사가 틀리면 공모전 목록(2026 · 2025 의 `award`) 해시가 달라진다 | 10a · 10b · 전환일 · 7일 |
| 화면 | 브라우저(ego-browser)로 첫 화면 · 작품 상세 각 한 번 | 정상 표시 | 10b · 전환일 |
| 새 함수로 옮겨 감 | CloudWatch `readerboard-web-api` Errors 0, 옛 `np-trend-webapp-api` Invocations 가 멈춤, `readerboard-web-warmer` 로그 상태 200 | | 10b 다음 날 |

## 알림 · 감시

스크립트로 볼 수 없다 — 모두 수동.

| 무엇 | 어떻게 | 기대 | 언제 |
|---|---|---|---|
| 알람 상태 알림 | Task 7 Step 5 의 가짜 `ALARM → OK` 이벤트로 `aws lambda invoke --function-name readerboard-notify` | Discord 에 멘션 없는 한 건(SSM 웹훅 읽기 · 전송 확인) | 1단계 apply 뒤 |
| 파이프라인 실패 알림(실제 경로) | 데일리 「늦은 재실행 거절」 실행 | 규칙 `readerboard-pipeline-failure` → Discord(멘션) + 이메일 한 건씩 | 전환 뒤 첫 주 중 한 번 |
| 사용량 보고 | Discord 의 매일 09:30 KST 보고(스케줄 `usage-watch`, 옛 `novelflow-usage-watch` 와 같은 `cron(30 9 * * ? *)` · Asia/Seoul) | 매일 한 건, 지출 칸은 새 예산이 채워진 다음 날부터 | 1단계 다음 날 · 7일 |
| 알람 5개 | `aws cloudwatch describe-alarms --alarm-name-prefix readerboard- --query 'MetricAlarms[].[AlarmName,StateValue]'` | 5개. live 전에는 no-success 알람이 누락을 위반으로 보지 않아(Task 13 — `actions_enabled` 는 이메일만 막고 Discord 규칙은 못 막는다) OK 또는 INSUFFICIENT_DATA. live PR 에서 누락 = 위반으로 바뀌므로, 마지막 성공(리허설)에서 26시간이 지나도록 첫 live 성공이 없으면 그 사이 ALARM → OK 가 한 번 온다 | 3단계 apply 뒤 · 7일 |
| 옛 알림 끔 | `aws events describe-rule --name novelflow-pipeline-failure --query State`(·`novelflow-alarm-state`) | DISABLED, 옛 파이프라인 실패도 새 규칙으로 온다(설계와 달라진 점 3) | 1단계 Step 6 뒤 |

## 보안

| 무엇 | 어떻게 | 기대 | 언제 |
|---|---|---|---|
| 키 없는 호출 거절 | `curl -s -o /dev/null -w '%{http_code}\n' https://<REST API ID>.execute-api.ap-northeast-2.amazonaws.com/prod/api/dates`(REST API ID 는 계획 Task 8, `x-api-key` 없이, API Gateway 로 바로 — CloudFront 를 거치면 오리진 헤더가 키를 붙인다). 키 없는 요청은 사용량 계획에 잡히지 않는다 | 403 | 10b · 전환일 |
| 환경 변수에 비밀값 없음 | `aws lambda get-function-configuration --function-name <readerboard-*> --query 'keys(Environment.Variables)'`(이름만 — 값을 찍는 `Environment` 그대로는 쓰지 않는다) | `*_PARAM` 같은 매개변수 이름만, `DISCORD_WEBHOOK_URL` · `ALGOLIA_ADMIN_API_KEY` · `API_KEY` 없음 | 각 단계 apply 뒤 |
| plan 댓글 · CI 로그 | Terraform PR 의 plan 댓글 · Actions 로그 | 주소와 동작 · 개수만, 값 없음. `data` 스택 교체 · 삭제 0(CLAUDE.md 「Git」) | Terraform PR 마다 |
| 리포에 계정 ID 없음 | `git diff main | grep -c "$(aws sts get-caller-identity --query Account --output text)"` | 0(12자리 숫자 패턴으로 찾으면 테스트의 가짜 계정 ID `123456789012` · 해시 조각에 걸린다) | Terraform PR 마다 · 기준값을 다시 떴을 때 |
| 새 버킷 공개 차단 | `aws s3api get-public-access-block --bucket <readerboard-*>` | 4개 모두 true(프론트 버킷도 OAC 라 공개 불필요) | Task 10a · 12 apply 뒤 |

## 차이 읽는 법

- `빠짐: X` = 기준값에 있고 지금 없음, `새로 생김: X` = 그 반대, `바뀜: X: 전 → 후` = 타입 · 개수 · 있음 여부 · 해시가 다름. 줄에는 경로와 타입 · 개수 · 해시만 나온다.
- 데일리 · 공모전 절의 차이는 실패로 본다: 필드가 빠지거나(새 크롤러 · 적재 환경 변수), 항목 수가 줄거나(받기 실패 · 적재 권한), 특수 항목이 null(적재 단계 실패) — 그날 로그부터 본다.
  - 예외 — 데일리의 **조건부 필드**는 그날 데이터에 따라 생긴다. 기준값(2026-12-08)에 없으므로 `새로 생김` · 타입 추가로만 나오고 `빠짐` 으로는 나오지 않는다. 아래 줄만 나오면 정상이다(2026-12-09 실측: 공모전 12-01~12-08 모두 차이 없음, 데일리는 이 줄들만).
    - `SerialStatus` 새로 생김 + `Badges[].class` 에 `null` · `Badges[].color` 에 `str` 추가 — 연재 상태 배지(연재중단 · 연재지연 등, class 가 `s_inv` 하나 + 배경색 style)가 있는 작품이 순위에 든 날(`crawler/app.py` `_extract_badge_spans` · `_serial_status_from_badges`). 12-01~12-03.
    - `RetentionFetchError` · `RetentionFetchError[]` 새로 생김 — 잔류율 재료를 재시도 뒤에도 못 받은 작품이 있는 날(`crawler/app.py` `_collect_retention`). 12-06.
    - 2026 공모전 표에도 같은 조건부 필드(`RetentionFetchError`)가 생긴다 — 2026-12-10 · 12-13 실측: 노벨피아가 빈 본문의 200 을 돌려준 날이라 서버 쪽 원인이며 회귀가 아니다.
- 웹 `sha256` 차이는 실패다(옮긴 데이터가 다르거나 웹 API 환경 변수 — 테이블 이름 · `HIDE_ADULT_CONTENT` · 수상작 ID — 가 다르다). 단 아래 「기준값을 다시 뜨는 경우」를 먼저 본다.
- 공모전 태그 랭킹(`/api/contests/2026/ranks/tags/{c}` · `/api/contests/2025/ranks/tags/{k}`)은 `score_linear` 로만 정렬한 뒤 `Rank` 를 매겨(`main.py` `get_contest_tags_by_date`),
  점수가 같은 태그끼리의 순서는 DynamoDB 지도의 키 순서를 따른다. 내보내기 · 가져오기로 그 순서가 바뀌면 해시가 달라질 수 있다 — 두 응답을 `tag` 로 맞춰 보아 행 · 점수는 모두 같고
  **같은 점수 태그끼리 `Rank` 만 맞바뀌었으면** 회귀가 아니다(옮긴 데이터는 같다).
- 최신 엔드포인트(해시 없는 13개 — `/api/dates`, 작품 최신 · 작가 · 연재 기록 · 분석 리포트, 공모전 날짜 · 쇼케이스(2025 쇼케이스는 표지가 없으면 데일리 최신 행의 표지로 채움) 등)는 날마다 내용이 바뀌어,
  드물게 비어 있던 목록 · 지도가 채워지며 `새로 생김: ...[]` 같은 모양 차이가 날 수 있다. 같은 경로가 다음 날에도 이어지는지 보고 판단한다.

## 기준값을 다시 뜨는 경우

지난 날짜 응답은 데이터가 같아도 다음 때 바뀐다. 이때는 **옛 시스템이 살아 있는 동안** `snapshot --target old --out docs/superpowers/specs/e2e-baseline/<오늘>.json` 으로 다시 떠서
같은 날짜로 한 번 더 `compare` 차이 0 을 확인하고, `grep -c <계정 ID>` 가 0 인지 본 뒤 커밋한다(옛 기준값 파일은 남긴다).

- 성인작 차단 목록(`ADULT_BLOCKLIST`)을 다시 만들었을 때 — 목록 · 태그 응답에서 빠지는 작품이 바뀐다(백엔드는 600초 캐시하니 10분 뒤에 뜬다).
- 수상작 ID(`*_IDS_2025` · `*_IDS_2026`)를 바꿨을 때 — 공모전 목록의 `award`.
- 지난 날짜에 필드를 소급했을 때(`scripts/reparse_raw.py` · `backfill_*.py`) — 모양과 해시가 함께 바뀐다.
- 백엔드 응답 형식을 바꾸는 배포(웹 PR)가 기준값 뒤에 나갔을 때.
- 스크립트의 `PAST`(고정한 지난 날짜) · `WEB` 표를 바꿨을 때.
