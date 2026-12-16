# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

이 파일은 코딩 에이전트(및 사람)를 위한 리포 안내서입니다. 작업 시작 전에 읽어주세요.

## 이 프로젝트가 하는 일

노벨피아 일별 랭킹을 수집·분석하는 서버리스 데이터 엔지니어링 프로젝트입니다. 전체 그림은 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), 설계 근거는 [docs/DECISIONS.md](docs/DECISIONS.md)를 보세요.

### 큰 그림 (여러 파일을 읽어야 보이는 것)

- **데이터 흐름**: 크롤러(`crawler/app.py`, Step Functions가 소설 1편당 Lambda 1회) → SQS →
  `crawler/consolidate_data.py`가 수량 검증 후 `{date}.jsonl`을 S3에 커밋 + 원본 HTML 묶음을 raw 버킷에 PUT
  → S3 트리거로 `data-pipeline/data_ingestion.py`가 DynamoDB 적재 → Streams로 `update_search_index.py`가 Algolia 동기화.
  공모전 2025(`contests/2025/`)는 Express 5분 제한 때문에 SQS Task/Result 큐 + 완료 폴링 구조였고 **2026-10-12 수집을 끝냈습니다**
  (공모전은 일정에 맞춰 약 1년만 받고 사람이 끝냄 — OPERATIONS 「공모전 수집 종료」).
  2026(`contests/2026/`)은 같은 구조로 시작해 2026-10-02 자정분부터 Distributed Map 판으로 돕니다(SQS 판은 2026-10-04 삭제).
- **DynamoDB는 테이블당 PK=`ID`, SK=`Date` 하나에 특수 항목이 섞여 있습니다.** 소설 스냅샷 외에
  `STATS#<date>`(태그 통계), `RSNAP#<date>`(분석 리포트용 압축 스냅샷), `AVAILABLE_DATES`,
  `ADULT_BLOCKLIST`, `RUN_LOCK#<date>`(예약 실행 날짜 잠금)가 같은 테이블에 있습니다. 전체 스캔·날짜 조회 코드를 짤 때 이 항목들을 걸러야 합니다.
- **백엔드는 `webapp/backend/api/main.py` 한 파일**(엔드포인트 + 정책 초크 포인트)이고, 분석 리포트 계산만
  `analysis_report.py`로 분리돼 있습니다. 이 모듈은 I/O도 성인작 판정도 하지 않습니다 — 이미 걸러진 데이터만 받습니다.
- **적재 시점에 판정을 굳히지 않습니다.** `RSNAP`·백필 스크립트 모두 `IsAdult`를 그대로 싣고, 판정은 백엔드
  `_is_adult_item()` 한 곳에서만 합니다(차단 목록이 나중에 갱신돼도 과거에 반영되도록).
- **과거 데이터 소급은 재크롤링이 아니라 `scripts/`로 합니다**: `reparse_raw.py`(원본 HTML에서 새 필드 추출,
  `EXTRACTORS`에 추가), `backfill_ranking_snapshots.py`(RSNAP 소급), `build_adult_blocklist.py`(차단 목록 생성).
  셋 다 실제 AWS 리소스를 건드리니 **먼저 `--dry-run`**으로 돌리세요.

## ⚠️ 변경 전 반드시 확인

**겉보기엔 버그·비효율처럼 보여도 의도된 설계인 경우가 있습니다.** 아래를 "고치기" 전에 [docs/DECISIONS.md](docs/DECISIONS.md)를 먼저 확인하세요. 대표적으로:

- **데일리는 캘린더 -1일, 공모전은 실제 수집일 기준**으로 previous date를 계산합니다. 통일하지 마세요 (공모전 `view_change`가 깨짐).
- **공모전 파서는 인증 쿠키를 쓰지 않습니다.** 익명 세션이 의도입니다.
- **데일리의 로그인·성인 모드는 표지가 아니라 커버리지 때문입니다.** 빼면 랭킹에서 성인작이 통째로 빠지고(실측 26.4%), 수량 검증도 못 잡습니다. 단순화 명목으로 제거 금지. 로그인은 requests 로 하고(2026-12-09), `LoginFailed` 면 상태 머신이 옛 Playwright 이미지 함수로 넘어가 같은 날 값을 지킵니다.
- **2025 공모전 태그는 구 3-track 스코어링**을 유지합니다. 2026부터는 대표 순위가 일간 순위라 태그도 일간 순위 기준 2-track(`DAILY_TAG_STATS#<date>`, 화면은 데일리와 같은 `DailyTagBoard`)이고, 구 3-track `TAG_STATS#`도 비교용으로 계속 쌓입니다.
- **성인작 판정은 등급 배지 `p.in-badge span.b_19`**입니다. `span.b_19`로 넓히면 회차 배지까지 잡히고, 정규식으로 HTML을 훑으면 `<script>` 안 템플릿 문자열 때문에 일반작이 전부 오판됩니다. 표지 이미지나 태그로 판정하려는 시도는 실측으로 폐기됐습니다.
- **성인작 제외 장치는 운영에서 켜져 있습니다**(2026-12-06 다시 켬 — Lambda `readerboard-web-api` 환경 변수 `HIDE_ADULT_CONTENT=true`, `infra/app/web.tf` 에서 넣음, 코드 기본값은 꺼짐. 2026-09-27~12-06 은 껐었음). 켜면 판정은 `ADULT_BLOCKLIST`(과거 전 기간) **∪** `IsAdult`(매일 갱신)의 합집합이며(`_is_adult_item()`), 둘 중 하나만 쓰면 빈틈이 생깁니다. 목록은 `_apply_content_policy_all()`, 단건은 `_apply_content_policy()`만 지나야 하고 우회 경로를 만들지 마세요. 프론트에 성인작 분기를 만들지 마세요.
- **모든 표지는 동일하게 기본 블러 + 토글입니다.** 성인작 표지도 같은 규칙이며, 성인작 전용 표지 단계(잠금 등)는 두지 않습니다.
- **Algolia 검색은 의도적으로 필터하지 않습니다.** 별도 색인이라 백엔드 필터가 닿지 않고 제목 검색에 노출되지만, 목적이 존재 은폐가 아니라 배려이므로 그대로 둡니다.
- **태그 랭킹은 뺄셈으로 필터합니다**(`_tag_stats_without_blocked`). 세 지표가 소설 단위 단순 합이라 성립합니다. 목적은 점수 정확도가 아니라 목록에서 태그 이름을 없애는 것입니다. 차단 목록은 600초 캐시되니 검증 시 주의하세요.
- **표지 마스킹은 포트폴리오 기간 한정 일시 정책**입니다. 이걸 근거로 인증 쿠키 파이프라인을 건드리지 마세요(표지를 가리는 것과 표지 데이터를 확보하는 것은 별개).
- **표지를 그리는 유일한 경로는 `NovelCover`**이고, 백엔드는 `_prepare_cover_fields()` 하나를 지납니다. 표지 URL 정리와 `is_adult` 부여를 다시 분리하지 마세요(누락이 타입 체크를 통과합니다).
- **잔류율(초반/최신)의 30화·1화 기준은 의도된 선택입니다.** 커뮤니티에서 통용되는
  연독률은 `(최신−3)화 / 4화`지만 그건 문피아의 편당 결제 구조에서 나온 기준입니다.
  노벨피아는 무료분이 15화(그 두 배가 30화)이고 정액제라 1화 이탈 자체가 신호입니다.
  커뮤니티식으로 갈아타면 회차 수 편향의 **방향만 뒤집힙니다**(실측 +0.70 → −0.64).
  최신화에 3화 오프셋을 주는 것도 금지 — 연참하면 3화 전이 3시간 전일 수 있습니다.
- **잔류율은 "같은 사람이 계속 읽는 비율"이 아닙니다.** 표시 조회수 기반이고 그 값은
  계속 자랍니다(6일간 328건 전부 증가). 노벨피아 공식 지표 '독자지수'는 감상인원(사람 수)
  기반이라 다른 것이며, 회차별 감상인원은 외부에 노출되지 않아 재현할 수 없습니다.
- **유효 회차 30개 미만이면 초반 잔류를 계산하지 않습니다**(`None` → 화면 `-`).
  `최신화/1화` 같은 대체 계산으로 채우지 마세요 — 표시 없이 정의가 바뀌어 정렬이 오염됩니다.
- **연재(올린 날)는 연재 기록(`readerboard-episode-history`, 실제 회차 목록)에서만 셉니다.** 회차 수 전날 대비 차이로 되돌리지 마세요 —
  삭제와 업로드가 겹치면 업로드가 가려집니다(378108). 화면은 `/api/uploads` 하나를 씁니다. 날짜는 목록 날짜(예약 공개는 공개일로 찍힘 — 실측),
  지운·다시 올린·BONUS 회차도 셉니다. 2025 공모전은 기록하지 않습니다(연재 줄을 숨김).
  기록은 바뀐 밤에만 쓰고 나머지 밤의 확인 시각은 `readerboard-episode-checks`(확인 시각 테이블)에 남으므로(2026-12-09), **마지막 확인은 기록 `CheckedAt` 을 바로 읽지 말고
  `episode_history.with_check(기록, 확인 시각)` 로** 읽습니다 — 바로 읽으면 바뀌지 않던 작품의 최근 날이 '모름'이 됩니다.
- **원본 HTML은 스크립트째로 남깁니다.** `<script>`를 빼면 용량이 반이 되지만(91→42KB)
  "여기엔 값어치가 없다"를 미리 굳히는 것이라 ELT의 취지에 어긋납니다. 대신 비밀값만
  치환합니다. 압축은 **반드시 묶어서 zstd** — gzip은 윈도 32KB라 묶어도 이득이 0입니다.
- **연재 상태는 `p.in-badge` 안에서 `b_*` class가 없고 텍스트가 있는 span**입니다.
  `b_`로 시작하는 class만 걷으면 연재중단·연재지연이 통째로 사라집니다(그 배지는 class가
  `s_inv` 하나뿐). 아는 값으로 좁히지 마세요 — 모르는 상태가 조용히 사라집니다.
- **SQS purge 는 상태 머신 첫 단계에서 하고 뒤에 Wait 65초를 둡니다.** purge 는 최대 60초 동안
  그 사이 보낸 메시지도 지울 수 있습니다(2026-09-11 공모전 작업 599건 유실). purge 를 Lambda 로
  되돌리거나 대기를 줄이지 마세요.
- **하루의 값은 제시간 값입니다.** 늦은 재실행 거절(데일리 21:15 KST, 공모전 D+1 00:30 KST)과 자동 재실행 1회는 의도입니다.
  마감을 늘리거나 우회 입력을 만들지 마세요. 받기가 끝난 공모전 날은 원본 재계산(`reprocess`)으로 살립니다.
- 새로운 "왜"를 알게 되거나 결정을 내리면 DECISIONS.md에 항목을 추가하세요.

## 리포 구조

```
crawler/                  데일리 랭킹 크롤러 (Lambda zip)
contests/2025/            공모전 파이프라인 (id_collector, detail_parser)
data-pipeline/            S3→DynamoDB 적재 + Algolia 동기화 Lambda
utils/                    lambda_warmer, discord_notify(알림 입구) 등
webapp/backend/api/       FastAPI 백엔드 (Mangum으로 Lambda 실행)
webapp/frontend/          React + TypeScript + Vite SPA
scripts/                  수동 실행 백필·재파싱 스크립트 (로컬에서 AWS 자격증명으로 실행)
docs/                     ARCHITECTURE, DECISIONS, OPERATIONS
```

## 로컬 실행 / 빌드 / 린트

```bash
# 백엔드 (webapp/backend/.env 필요 — .env.example 복사)
cd webapp/backend && python api/main.py        # http://localhost:8000

# 프론트엔드 (webapp/frontend/.env* 필요 — .env.example 참고)
cd webapp/frontend && npm install && npm run dev
cd webapp/frontend && npm run build            # tsc -b && vite build
cd webapp/frontend && npm run lint             # eslint
cd webapp/frontend && npm test                 # vitest (src/**/*.test.ts, 순수 로직)
cd crawler && python -m unittest discover -p 'test_*.py'   # 파이썬 테스트(폴더마다 같은 식, backend 는 -s tests)
cd webapp/frontend && scripts/shots.sh /tmp/shots /novels/rankings   # 360/768/1200 × 라이트·다크 스크린샷(dev 서버 필요)

# 과거 데이터 소급 (예시 — 전체 옵션은 각 스크립트 docstring)
python scripts/reparse_raw.py --date 2026-09-05 --novel-id 610 --dry-run --show 3
python scripts/backfill_ranking_snapshots.py --dry-run
```

**자동화된 테스트는 프론트 순수 로직(`src/utils/*.test.ts`, vitest)과 폴더별 파이썬 unittest(`webapp/backend/tests` · `crawler` · `data-pipeline` · `scripts` · `utils` · `contests/*/contest_*` 의 `test_*.py`), 비밀값 · 화면 HTML 주입 검사(`scripts/check_secrets.py`)이고, CI(`.github/workflows/ci.yml`)가 PR 과 main 에서 돌립니다.** 화면은 `npm run build`(타입 체크 포함)·
`npm run lint`·`scripts/shots.sh` 스크린샷으로, 백엔드는 로컬 서버를 띄워 해당 엔드포인트를 직접 호출해 검증합니다. 로컬 백엔드도 실제 DynamoDB를 읽습니다(AWS 자격증명 필요, 리전 `ap-northeast-2`).

배포 절차는 [docs/OPERATIONS.md](docs/OPERATIONS.md).

## 컨벤션 / 함정

- **벤더드 의존성 디렉토리는 커밋하지 않습니다**: `venv/`, `node_modules/`, Lambda zip용 `package/`.
  `package/`는 전역 패턴이 아니라 디렉토리별로 `.gitignore`에 등록돼 있습니다(`data-pipeline/`, `webapp/backend/`,
  `contests/2025/contest_id_collector/`). 다른 곳에 `package/`를 만들면 `.gitignore`에도 추가하세요.
- **시크릿 금지**: `webapp/**/.env`, 백엔드 award ID, AWS 계정 번호 등은 커밋 금지. 예시는 `.env.example`로. CI `secrets` 잡(`scripts/check_secrets.py`)이 비밀값 패턴을 모든 파일과 PR 커밋에서 찾습니다 — 걸리면 지우는 것만으론 부족하고(공개 저장소) 값을 폐기 · 교체합니다.
  화면 코드(`webapp/frontend/src`)에는 `dangerouslySetInnerHTML` · `innerHTML` · `eval` · `javascript:` 같은 HTML 주입 지점을 두지 않습니다 — 보안 봇이 화면만 바뀐 PR 을 보지 않아 같은 잡이 막습니다.
- `WORKLOG.md`, `todo.md`, `bugfix.md`는 gitignore된 **개인 스크래치**입니다. 공유할 결정은 스크래치가 아니라 [docs/DECISIONS.md](docs/DECISIONS.md)에 남기세요.
- **main 에 머지하면 CI 가 data · app · 웹을 배포합니다**(DECISIONS 2026-12-09 「머지하면 CI 가 배포한다」, 절차는 OPERATIONS 「머지 = 배포」). 수집 시간(KST 20:45~21:20 · 23:45~01:00)에 머지하면 배포가 끝날 때까지 기다리고, data 스택에 교체 · 삭제가 있으면 배포하지 않고 멈춥니다(사람이 확인). 로컬 `make apply` 는 비상용입니다(사용자 승인).
- 백엔드 배포 패키지에는 `api/` 아래 모듈이 **전부** 들어가야 합니다(`main.py`가 `analysis_report`를 import). 운영 zip 을 묶는 `infra/scripts/build.py`(`web-api`)는 `api/*.py`만 담으므로, `api/` 아래에 하위 폴더를 만들면 그것도 바꾸세요.
- `raw_store.py`는 `crawler/`·`contests/2025/contest_detail_parser/`·`contests/2026/contest_detail_parser/`에 **같은 파일이 복사**돼 있습니다(zip 이 따로 묶임). 2026 파서의 `extract.py`도 크롤러 추출 규칙(배지·연재 상태·인생픽·잔류율)의 복사본입니다. 한쪽을 고치면 다른 쪽도 맞추세요.
  `episode_history.py`(연재 기록 해석·병합)도 `crawler/`(원본)·`contests/2026/contest_detail_parser/`·`webapp/backend/api/` 사본입니다 — `bash scripts/check_copies.sh`.
- crawler zip 은 Lambda **두 개**(`readerboard-daily-get-ranking` · `-get-novel-data`)가 핸들러만 달리 씁니다. 로그인 대체 경로 `readerboard-daily-get-ranking-browser` 는 옛 Playwright 이미지를 digest 로 고정한 별도 함수입니다(당분간, DECISIONS 2026-12-09). 프로젝트 이름은 **Readerboard**입니다(2026-12-08, 옛 이름 NovelFlow · NP-Trend). AWS 리소스 이름은 모두 `readerboard-*` 입니다(Terraform 이전 완료, 옛 리소스는 2026-12-16 삭제). 예외 둘만 옛 이름 그대로입니다: WAF ACL `novelflow-web-plan`(Free 요금제 ACL, DECISIONS 2026-12-09)과 조사용으로 남긴 옛 로그 그룹(보존 365일, 스스로 만료). 이름을 코드에서 임의로 바꾸지 마세요(배포된 리소스를 못 찾습니다). **새로 만드는 리소스도 `readerboard` 이름**을 씁니다.
- DECISIONS.md는 **append-only**입니다. 항목을 지우지 말고, 바뀐 결정은 새 항목을 쓰고 이전 항목 `상태`를 `대체됨 (→ 날짜)`로 바꿉니다. 템플릿은 파일 상단 「작성 규칙」.
- DynamoDB Decimal은 `_convert_decimals()`로 변환합니다(`json.loads(json.dumps())` 이중 변환 대신).
- 태그 통계 pruning(등장 < 2회)의 근거는 **용량이 아니라 노이즈 제거**입니다 — STATS 항목 실측 12.9KB로 400KB 상한의 3%뿐입니다.
- 색은 `webapp/frontend/src/styles/tokens.css` 토큰으로만. 글자색을 바꾸면 `node webapp/frontend/scripts/contrast.mjs`로 4.5:1을 확인합니다.
- 프론트 스타일은 `bootstrap.min.css`보다 **먼저** 로드됩니다(`main.tsx` import 순서). 같은 우선순위의 `body` 규칙과 `:root`의 `--bs-*`는 Bootstrap이 이기니, 서체·제목색은 토큰이 아니라 선택자로 직접 지정하세요.
- iOS Safari: sticky `top:0` 헤더에 `backdrop-filter` 금지(상태바 색상 lock-in 버그). theme-color는 이중 meta의 `media` 속성 swap으로 갱신.

## Git — trunk 기반 + PR (1인, AI 리뷰)

- **`main` = 운영에 배포된 상태.** main 에 직접 커밋하지 않습니다. 배포하지 않을 변경은 main 에 올리지 않습니다.
- 작업은 main 에서 짧게 사는 브랜치로: `<type>/<요약>`, type 은 `feat` · `fix` · `refactor` · `docs` · `chore`
  (예: `fix/sqs-purge-race`). 오래 걸리는 작업(웹 개편 등)은 main 을 자주 rebase 해 갈라짐을 줄입니다.
- **오래 사는 웹 브랜치에 파이프라인 코드(crawler·contests·data-pipeline·scripts)를 섞지 않습니다.** 웹은 사용자가 따로
  배포하므로 거기 들어간 파이프라인 변경은 배포되지 않은 채 남습니다(2026-10-04: 09-30 인생픽·연재 요일 추출이 웹 브랜치에만
  있어 데일리에 한 번도 실리지 않았다). 파이프라인 변경은 main 에서 딴 짧은 브랜치로 따로 합칩니다.
- **main 에는 PR 로 합칩니다.** 이력은 semi-linear(main 위로 rebase 한 뒤 머지 커밋 — 그래프에 PR 단위가 남음):
  `git rebase main` → `git push -u origin <branch>` → `gh pr create`(본문 구조는 아래)
  → CI 가 테스트를 먼저 돌리고, **통과한 커밋만** Orca 리뷰 봇(목적별: 버그 · 규칙 · 보안 — 그 PR 이 바꾼 경로에 드는 봇만, `.github/review-scope.json`: 문서만 바꾸면 규칙 봇만, 화면 코드까지면 보안 봇은 빠짐)이 리뷰해 결과를 PR 댓글로 남기며 같은 결과를 봇의 Orca Home 채팅에서도 전함
  (Orca `github.ci_passed` — 첫 리뷰도 다시 보기도 같음. 구현 세션은 푸시 뒤 `~/.orca/bots/relay-review-results wait <owner/repo#번호>` 를 백그라운드로 돌려 CI 실패나 리뷰 결과를 받음)
  → 지적마다 고쳐서 푸시하거나 근거를 달아 PR 댓글로 답함. 새 커밋이 오면 테스트부터 CI 전체가 다시 돌고, 통과하면 범위에 드는 봇이 모두 다시 봄(지적이 없던 봇도)
  → 범위에 드는 봇의 결과가 모두 달렸고(`wait` 가 건너뛴 봇을 알려 줌) 지적이 모두 처리됐으며(다시 보기에서 새 지적 없음) CI 가 통과하면 에이전트가 머지합니다(2026-12-07 사용자 위임 — 머지가 곧 배포, 2026-12-09):
  main 보다 뒤처졌을 때만 `git rebase main` → `git push --force-with-lease`, 그다음 `gh pr merge --merge --delete-branch`
  → `git switch main && git pull --ff-only` → 그 main 실행의 deploy 잡을 `gh run watch` 로 끝까지 보고 결과를 사용자에게 알립니다.
- **PR 본문은 맨 위의 요약과, 그 아래 접어 둔 작업 기록으로 씁니다.** 요약은 사람이 이 PR 의 목적과 무엇을 어떻게 왜 바꿨는지 알려고 먼저 읽고,
  작업 기록은 나중에 사람이나 에이전트가 찾아 읽습니다. 둘을 합쳐 diff 와 PR 만 보고도 무엇을 왜 바꿨는지 알 수 있게 씁니다. 제목은 한 줄 요약.
  - **요약**(1,000자 안팎, 소제목 없이): 첫 문단에 이 PR 이 무엇인지 한두 문장. 여러 PR 로 이어지는 작업이면 흐름 그림 하나(코드 블록, 위에서 아래로 한 줄에 한 단계).
    그다음 굵은 표지 항목으로 목적 · 바꾼 것 · 어떻게 · 왜를 적고, 확인 결과는 한 줄로. 주요 결정은 결정마다 이유를 같은 항목에, 머지 뒤 할 일이나 주의할 점은 마지막에.
    이름은 읽는 사람이 직접 찾아볼 것만 쓰고 나머지는 말로 풉니다.
  - **작업 기록**: `<details><summary>작업 기록</summary>` 안에 접어 둡니다(`<summary>` 줄 다음에 빈 줄을 둬야 안의 마크다운이 보임).
    접어 둔 내용도 PR 본문이라 GitHub 검색과 `gh pr view` 에 그대로 나옵니다.
    ① 첫 문단에 무엇을 왜 + 어디서 나온 일인지(전수 조사 · 사용자 요청 · 장애 날짜 등)
    ② `## 바꾼 것` — 항목마다 `###` 제목 아래 문제(재현할 수 있게 입력과 결과) · 원인(파일 · 함수) · 고친 방법과 그렇게 한 이유,
    일부러 손대지 않은 것(기능 추가면 필요한 이유와 방법) ③ `## 확인한 내용` — 실행한 명령과 결과, 실측 수치
    ④ `## 영향` — 머지하면 CD 가 배포하는 곳(웹 · 백엔드 Lambda · 파이프라인), 데이터 변경 여부, 관련 DECISIONS 항목.
    검색에 걸리도록 함수 · 엔드포인트 · 테이블 항목 이름과 작품 번호 · 날짜 같은 고유값을 그대로 적습니다.
  - 되돌리는 방법은 적지 않습니다(어느 PR 이든 revert 후 재배포로 같음). 자연스러운 한국어로 — 영어 PR 양식의 'Why · Test' 같은 제목을 옮기지 않습니다.
    일반 PR 양식(Summary · Changes · Testing)도 따르지 않습니다 — 그 절들은 작업 기록의 ①~④와 겹칩니다(DECISIONS 2026-12-09).
- **리뷰 지적은 의견입니다.** 맞으면 고치고, 의도된 설계(이 파일 「변경 전 반드시 확인」 · DECISIONS.md)를 지적한 것이면 고치지 말고
  그 항목을 근거로 답합니다. 답은 `[반영]` · `[오탐]` · `[의도됨]` · `[무관]` 중 하나로 시작합니다(봇의 잡음을 나중에 세기 위해).
  **CI 의 Terraform plan 댓글(`data` · `app`)도 리뷰 · 머지 조건입니다**: 바뀌는 목록이 PR 의도와 맞는지(인프라 · Lambda 코드를 건드리지 않은 PR 은 `변경 없음`), `data` 스택에 교체 · 삭제가 없는지를
  봇 리뷰와 머지 직전에 함께 봅니다(plan 전용 봇은 두지 않음 — 리뷰 봇이 PR 댓글을 읽음, DECISIONS 2026-12-08). 어긋나면 머지하지 않고 사용자에게 알립니다.
  같은 지적이 되풀이되거나 리뷰가 놓친 것이 있으면, 봇이 무엇을 못 봤는지 따져 이 파일 · DECISIONS.md 에 반영합니다. 필수 검사 · 승인 같은 강제 게이트는 두지 않습니다. 리뷰는 첫 리뷰를 포함해 3회까지입니다 — 세 번째에도 고칠 지적이 나오면 더 푸시하지 않고 사용자에게 알립니다. 리뷰는 이 PC 의 Orca 가
  켜져 있을 때만 돌므로, 머지 전에 범위에 드는 봇의 결과 댓글이 모두 달렸는지 봅니다.
- **main 에는 규칙 집합이 걸려 있습니다**(강제 푸시 · 삭제 금지 · PR 필수, 승인 0명 — DECISIONS 2026-12-10). 급한 수정도 PR 로 올립니다.
- **배포 태그는 없습니다.** main 이 곧 배포 상태이고 롤백은 revert PR 입니다(DECISIONS 2026-12-09 「머지하면 CI 가 배포한다」).
- 커밋 메시지는 한국어 한 줄 요약 + 본문에 "왜". 커밋 · 푸시 · PR 생성은 사용자가 요청할 때만. 머지는 위 조건을 채우면 에이전트가 합니다.
