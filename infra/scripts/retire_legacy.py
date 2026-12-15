"""옛 AWS 리소스(np-trend · NP-Trend · NpTrend · NovelFlow · novelflow 계열) 정리 — Task 18.

새 readerboard-* 파이프라인이 도는 지금 쓰이지 않는 옛 것을 지운다. 이름은 인벤토리
(docs/superpowers/specs/2026-12-08-aws-inventory.md)에서 가져온 목록뿐이다. 목록으로 찾아내는 것은 딱 네 가지다:
SSM `/NP-Trend/Contest2025/` 아래, 옛 테이블의 `pre-migration-*` 백업, 옛 Lambda 의 이벤트 소스 매핑, 옛 IAM 역할에 붙은 정책 · 인스턴스 프로파일.

  python infra/scripts/retire_legacy.py             # 목록만 출력(쓰기 호출 없음)
  python infra/scripts/retire_legacy.py --execute   # 실제로 지움

지우지 않는 것: WAF `novelflow-web-plan`(이름 그대로 운영), `readerboard/*` ECR(로그인 대체 Lambda 가 씀), `kei-health*`(다른 프로젝트),
새 `readerboard-*` 리소스. 옛 로그 그룹은 지우지 않고 보존 365일만 건다(조사용으로 남기고 1년 뒤 저절로 사라짐).
운영 테이블 4개는 `final-<날짜>` 온디맨드 백업이 AVAILABLE 이 된 뒤에만 지우고, 그 뒤 `pre-migration-*` 백업을 지운다.
"""
import argparse
import datetime
import time

import boto3
from botocore.exceptions import ClientError

REGION = "ap-northeast-2"
OLD_TABLES = ["NovelRanks", "NovelFlowEpisodeHistory", "NovelFlowContest2026", "ContestStats2025"]
CONTEST_2025_SSM = "/NP-Trend/Contest2025/"
LOG_RETENTION_DAYS = 365
BACKUP_POLLS = 180  # 10초 간격 30분

_LAMBDAS = [
    "np-trend-crawler-get-ranking", "np-trend-crawler-get-novel-data", "np-trend-crawler-consolidate-data",
    "np-trend-data-ingestion", "np-trend-algolia-updater", "np-trend-webapp-api", "np-trend-utils-lambda-warmer",
    "np-trend-contest-get-id-list", "np-trend-contest-check-completion", "np-trend-contest-consolidate-data",
    "np-trend-contest-detail-parser-2025", "np-trend-contest-id-collector-2025",
    "novelflow-contest-2026-id-collector", "novelflow-contest-2026-fanout", "novelflow-contest-2026-parser-dmap",
    "novelflow-contest-2026-consolidate-dmap", "novelflow-discord-notify", "novelflow-usage-watch",
]

# 서비스별 옛 이름(인벤토리 §1~§14). {acct} 는 실행 때 채운다.
LEGACY = {
    "schedule": ["run-np-trend-crawler-daily", "NovelFlowContest2026Daily", "NP-Trend-Warmer-Schedule",
                 "novelflow-usage-watch", "NovelFlowContest2026Prep", "RunContestDataPipelineDaily"],
    "rule": ["novelflow-pipeline-failure", "novelflow-alarm-state"],
    "state-machine": ["NpTrendCrawlerWorkflow", "NpTrendCrawlerExpressWorkflow",
                      "NovelFlowContest2026DMapWorkflow", "NpTrendContestDataPipelineMainWorkflow"],
    "lambda": _LAMBDAS,
    "queue": ["np-trend-crawler-queue", "np-trend-crawler-dlq", "np-trend-data-pipeline-dlq",
              "np-trend-contest-task-queue-2025", "np-trend-contest-result-queue-2025"],
    "alarm": ["novelflow-daily-no-success-26h", "novelflow-contest-2026-no-success-26h",
              "novelflow-daily-ingestion-errors", "novelflow-contest-2026-collector-errors", "np-trend-crawler-dlq-alarm"],
    "sns-topic": ["np-trend-crawler-failure-notifications"],
    "ecr": ["np-trend/crawler", "novelflow/contest-2026", "np-trend/contest2025"],
    "table": OLD_TABLES,
    "bucket": ["novelflow-raw-html-{acct}-ap-northeast-2-an", "novelflow-contest-2026-{acct}", "np-trend-data-ranking",
               "np-trend-contest-2025", "np-trend-frontend-assets", "readerboard-migration-{acct}"],
    "ssm": ["/NP-Trend/AUTH_COOKIES", "/NP-Trend/NOVELPIA_ID", "/NP-Trend/NOVELPIA_PASS", "/NovelFlow/ALGOLIA_USAGE_API_KEY"],
    "cloudfront-function": ["novelflow-spa-rewrite"],
    "cloudfront-oac": ["E211ZG90E92H0L"],
    "ecs-taskdef": ["np-trend-crawler-task:2", "np-trend-crawler-task:3", "np-trend-crawler-task:4"],
    "cfn-stack": ["Infra-ECS-Cluster-np-trend-cluster-d4113946"],
    "ecs-cluster": ["np-trend-cluster"],
    "iam-role": [
        "NpTrendCrawlerLambdaExecutionRole", "NpTrendCrawlerStepFunctionExecutionRole", "NpTrendWebappAPIRole",
        "novelflow-discord-notify-role", "novelflow-usage-watch-role", "novelflow-usage-watch-scheduler",
        "Amazon_EventBridge_Scheduler_SFN_029cc3c691", "Amazon_EventBridge_Scheduler_SFN_376ddf2108",
        "Amazon_EventBridge_Scheduler_LAMBDA_6bb16a892c",
        "Amazon_EventBridge_Invoke_ECS_1115174405", "Amazon_EventBridge_Scheduler_ECS_2b41f4ed14",
        "Amazon_EventBridge_Scheduler_LAMBDA_75b27cdb87",
        "StepFunctions-NpTrendContestDataParserExpressWork-role-7t1v7jr0e",
        "StepFunctions-NpTrendContestDataParserExpressWork-role-hj79docok",
        "StepFunctions-NpTrendContestDataParserExpressWork-role-n5tppzi2m",
        "StepFunctions-NpTrendContestDataPipelineMainWorkf-role-exgs611p9",
    ],
    # 연결 없는 고객 관리형 정책 6개(인벤토리 §12, 경로 /service-role/, 연결 0 — 읽기 전용 조회로 이름 확인). ARN 은 실행 때 만든다.
    "iam-policy": [
        "CloudWatchLogsDeliveryFullAccessPolicy-f9e604dd-1ba2-44cd-b6a7-17193c4d3ddb",
        "XRayAccessPolicy-7998631b-7a4d-4e28-99a6-defa8ad8c78e",
        "XRayAccessPolicy-2ae4feb1-bd5b-4d81-bd8c-6d8f7796dc91",
        "AWSLambdaBasicExecutionRole-f9aae117-1fd5-4d98-83b4-abb276f975de",
        "LambdaInvokeScopedAccessPolicy-46243b6d-0bbd-48f0-b145-28204c2bf706",
        "LambdaInvokeScopedAccessPolicy-85804d81-5133-4641-9a07-7e0d98056058",
    ],
    "log-retention": (
        ["/aws/lambda/" + n for n in _LAMBDAS]
        + ["/aws/lambda/np-trend-crawler-purge-sqs", "/aws/lambda/np-trend-crawler-save-to-s3",
           "/aws/vendedlogs/states/NpTrendCrawlerExpressWorkflow-Logs", "/aws/vendedlogs/states/MyStateMachine-Logs",
           "/aws/vendedlogs/states/NpTrendContestDataParserExpressWorkflow-Logs",
           "/ecs/np-trend-crawler-task", "/aws/ecs/containerinsights/np-trend-cluster/performance"]
    ),
}

# 지우는 순서. backup · iam-policy 는 이름을 목록으로 찾아내는 종류다(위 LEGACY 에 없음).
ORDER = ["schedule", "rule", "state-machine", "lambda", "queue", "alarm", "sns-topic", "ecr", "table", "backup",
         "bucket", "ssm", "cloudfront-function", "cloudfront-oac", "ecs-taskdef", "cfn-stack", "ecs-cluster",
         "iam-role", "iam-policy", "log-retention"]

_GONE = {"NotFound", "404", "NoSuchEntity", "NoSuchBucket", "NoSuchKey", "ResourceNotFoundException", "ParameterNotFound",
         "QueueDoesNotExist", "AWS.SimpleQueueService.NonExistentQueue", "NoSuchFunction", "NoSuchOriginAccessControl",
         "NotFoundException", "TableNotFoundException", "StateMachineDoesNotExist", "RepositoryNotFoundException",
         "NoSuchFunctionExists", "ClusterNotFoundException"}


def _gone(e):
    err = e.response.get("Error", {})
    return err.get("Code") in _GONE or (err.get("Code") == "ValidationError" and "does not exist" in err.get("Message", ""))


def _quiet(fn, **kw):
    """이미 없는 리소스는 '이미 지워짐'이라 오류가 아니다."""
    try:
        return fn(**kw)
    except ClientError as e:
        if not _gone(e):
            raise


def _excluded(name, kind):
    # kei-health 는 다른 프로젝트 리소스. readerboard/* ECR 은 로그인 대체 Lambda · 파서 이미지가 쓴다.
    low = name.lower()
    return "kei-health" in low or (kind == "ecr" and low.startswith("readerboard")) or (kind == "iam-policy" and "readerboard" in low)


def _arn(c, acct, service, resource):
    return f"arn:aws:{service}:{REGION}:{acct}:{resource}"


# ---------------------------------------------------------------- 이름 찾기

def _ssm_names(c, acct, ctx):
    found, token = [], None
    while True:
        kw = {"Path": CONTEST_2025_SSM, "Recursive": True, **({"NextToken": token} if token else {})}
        r = c["ssm"].get_parameters_by_path(**kw)
        found += [p["Name"] for p in r.get("Parameters", [])]
        token = r.get("NextToken")
        if not token:
            return found


def _backup_names(c, acct, ctx):
    out = []
    for t in OLD_TABLES:
        r = _quiet(c["dynamodb"].list_backups, TableName=t) or {}
        out += [f"{t}/{b['BackupName']}" for b in r.get("BackupSummaries", []) if b["BackupName"].startswith("pre-migration-")]
    return out


def _legacy_policy_arns(c, roles):
    """옛 역할에 붙은 고객 관리형 정책(역할을 지우기 전에 모아 둔다)."""
    out = []
    for role in roles:
        r = _quiet(c["iam"].list_attached_role_policies, RoleName=role) or {}
        out += [p["PolicyArn"] for p in r.get("AttachedPolicies", []) if not p["PolicyArn"].startswith("arn:aws:iam::aws:")]
    return list(dict.fromkeys(out))


def _names(kind, c, acct, ctx):
    base = [n.format(acct=acct) for n in LEGACY.get(kind, [])]
    if kind == "backup":
        base = _backup_names(c, acct, ctx)
    if kind == "iam-policy":
        base = [f"arn:aws:iam::{acct}:policy/service-role/{n}" for n in base] + ctx["policies"]
    if kind == "ssm":
        base += _ssm_names(c, acct, ctx)
    return [n for n in dict.fromkeys(base) if not _excluded(n, kind)]


# ---------------------------------------------------------------- 있는지 / 지우기

def _probe(kind, c, acct, n):
    """리소스가 있으면 True(log-retention 은 아직 보존 기간을 걸 일이 남았을 때만)."""
    if kind == "lambda":
        c["lambda"].get_function(FunctionName=n)
    elif kind == "state-machine":
        c["stepfunctions"].describe_state_machine(stateMachineArn=_arn(c, acct, "states", "stateMachine:" + n))
    elif kind == "queue":
        c["sqs"].get_queue_url(QueueName=n)
    elif kind == "schedule":
        c["scheduler"].get_schedule(Name=n, GroupName="default")
    elif kind == "rule":
        c["events"].describe_rule(Name=n)
    elif kind == "alarm":
        return bool(c["cloudwatch"].describe_alarms(AlarmNames=[n])["MetricAlarms"])
    elif kind == "sns-topic":
        c["sns"].get_topic_attributes(TopicArn=_arn(c, acct, "sns", n))
    elif kind == "ecr":
        c["ecr"].describe_repositories(repositoryNames=[n])
    elif kind == "table":
        c["dynamodb"].describe_table(TableName=n)
    elif kind == "bucket":
        c["s3"].head_bucket(Bucket=n)
    elif kind == "ssm":
        c["ssm"].get_parameter(Name=n)
    elif kind == "cloudfront-function":
        c["cloudfront"].describe_function(Name=n)
    elif kind == "cloudfront-oac":
        c["cloudfront"].get_origin_access_control(Id=n)
    elif kind == "ecs-taskdef":
        return c["ecs"].describe_task_definition(taskDefinition=n)["taskDefinition"]["status"] == "ACTIVE"
    elif kind == "ecs-cluster":
        return any(x.get("status") == "ACTIVE" for x in c["ecs"].describe_clusters(clusters=[n])["clusters"])
    elif kind == "cfn-stack":
        c["cloudformation"].describe_stacks(StackName=n)
    elif kind == "iam-role":
        c["iam"].get_role(RoleName=n)
    elif kind == "iam-policy":
        c["iam"].get_policy(PolicyArn=n)
    elif kind == "log-retention":
        groups = c["logs"].describe_log_groups(logGroupNamePrefix=n)["logGroups"]
        return any(g["logGroupName"] == n and g.get("retentionInDays") != LOG_RETENTION_DAYS for g in groups)
    return True


def _remove_table(c, n, sleep):
    d = c["dynamodb"]
    arn = d.create_backup(TableName=n, BackupName=f"final-{datetime.date.today():%Y-%m-%d}")["BackupDetails"]["BackupArn"]
    for _ in range(BACKUP_POLLS):
        status = d.describe_backup(BackupArn=arn)["BackupDescription"]["BackupDetails"]["BackupStatus"]
        if status == "AVAILABLE":
            break
        if status == "DELETED":
            raise RuntimeError(f"{n} final 백업이 DELETED 가 됐다 — 테이블을 지우지 않는다")
        sleep(10)
    else:
        raise RuntimeError(f"{n} final 백업이 {BACKUP_POLLS * 10 // 60}분 안에 AVAILABLE 이 되지 않았다 — 테이블을 지우지 않는다")
    if d.describe_table(TableName=n)["Table"].get("DeletionProtectionEnabled"):
        d.update_table(TableName=n, DeletionProtectionEnabled=False)
        d.get_waiter("table_exists").wait(TableName=n)
    d.delete_table(TableName=n)


def _remove_backup(c, n):
    table, name = n.split("/", 1)
    backups = c["dynamodb"].list_backups(TableName=table)["BackupSummaries"]
    # 되돌릴 사본(final-*)이 AVAILABLE 일 때만 옛 백업을 지운다.
    if not any(b["BackupName"].startswith("final-") and b["BackupStatus"] == "AVAILABLE" for b in backups):
        return
    for b in backups:
        if b["BackupName"] == name:
            c["dynamodb"].delete_backup(BackupArn=b["BackupArn"])


def _remove_bucket(c, n):
    s3 = c["s3"]
    while True:  # 마커 대신 지우고 다시 읽는다 — 모든 버전과 삭제 표시가 없어질 때까지
        r = s3.list_object_versions(Bucket=n)
        objs = [{"Key": o["Key"], "VersionId": o["VersionId"]} for o in r.get("Versions", []) + r.get("DeleteMarkers", [])]
        if not objs:
            break
        res = s3.delete_objects(Bucket=n, Delete={"Objects": objs, "Quiet": True})
        if res.get("Errors"):
            raise RuntimeError(f"{n} 객체 삭제 실패: {res['Errors'][0]}")
    s3.delete_bucket(Bucket=n)


def _remove_role(c, n):
    iam = c["iam"]
    for p in iam.list_attached_role_policies(RoleName=n)["AttachedPolicies"]:
        if _excluded(p["PolicyArn"], "iam-policy"):
            continue
        iam.detach_role_policy(RoleName=n, PolicyArn=p["PolicyArn"])
    for p in iam.list_role_policies(RoleName=n)["PolicyNames"]:
        iam.delete_role_policy(RoleName=n, PolicyName=p)
    for ip in iam.list_instance_profiles_for_role(RoleName=n)["InstanceProfiles"]:
        iam.remove_role_from_instance_profile(InstanceProfileName=ip["InstanceProfileName"], RoleName=n)
    iam.delete_role(RoleName=n)


def _remove_policy(c, n):
    iam = c["iam"]
    # 역할에서 뗀 뒤에도 다른 곳에 붙어 있으면 지우지 않는다
    if iam.get_policy(PolicyArn=n)["Policy"]["AttachmentCount"]:
        print(f"  건너뜀: {n.split('/')[-1]} 은(는) 다른 곳에 아직 붙어 있다")
        return
    for v in iam.list_policy_versions(PolicyArn=n)["Versions"]:
        if not v["IsDefaultVersion"]:
            iam.delete_policy_version(PolicyArn=n, VersionId=v["VersionId"])
    iam.delete_policy(PolicyArn=n)


def _remove(kind, c, acct, n, sleep):
    if kind == "schedule":
        c["scheduler"].delete_schedule(Name=n, GroupName="default")
    elif kind == "rule":
        ids = [t["Id"] for t in c["events"].list_targets_by_rule(Rule=n)["Targets"]]
        if ids:
            c["events"].remove_targets(Rule=n, Ids=ids)
        c["events"].delete_rule(Name=n)
    elif kind == "state-machine":
        c["stepfunctions"].delete_state_machine(stateMachineArn=_arn(c, acct, "states", "stateMachine:" + n))
    elif kind == "lambda":  # 이벤트 소스 매핑을 먼저 끊는다
        for m in c["lambda"].list_event_source_mappings(FunctionName=n)["EventSourceMappings"]:
            c["lambda"].delete_event_source_mapping(UUID=m["UUID"])
        c["lambda"].delete_function(FunctionName=n)
    elif kind == "queue":
        c["sqs"].delete_queue(QueueUrl=c["sqs"].get_queue_url(QueueName=n)["QueueUrl"])
    elif kind == "alarm":
        c["cloudwatch"].delete_alarms(AlarmNames=[n])
    elif kind == "sns-topic":
        c["sns"].delete_topic(TopicArn=_arn(c, acct, "sns", n))
    elif kind == "ecr":
        c["ecr"].delete_repository(repositoryName=n, force=True)
    elif kind == "table":
        _remove_table(c, n, sleep)
    elif kind == "backup":
        _remove_backup(c, n)
    elif kind == "bucket":
        _remove_bucket(c, n)
    elif kind == "ssm":
        c["ssm"].delete_parameter(Name=n)
    elif kind == "cloudfront-function":
        etag = c["cloudfront"].describe_function(Name=n)["ETag"]  # 지우기는 DEVELOPMENT 단계의 ETag 를 요구한다
        c["cloudfront"].delete_function(Name=n, IfMatch=etag)
    elif kind == "cloudfront-oac":
        etag = c["cloudfront"].get_origin_access_control(Id=n)["ETag"]
        c["cloudfront"].delete_origin_access_control(Id=n, IfMatch=etag)
    elif kind == "ecs-taskdef":
        c["ecs"].deregister_task_definition(taskDefinition=n)
    elif kind == "ecs-cluster":
        c["ecs"].delete_cluster(cluster=n)
    elif kind == "cfn-stack":
        c["cloudformation"].delete_stack(StackName=n)
        c["cloudformation"].get_waiter("stack_delete_complete").wait(StackName=n)  # 클러스터는 스택이 만들었다 — 스택이 먼저
    elif kind == "iam-role":
        _remove_role(c, n)
    elif kind == "iam-policy":
        _remove_policy(c, n)
    elif kind == "log-retention":  # 지우지 않는다 — 조사에 쓸 수 있게 두고 1년 뒤 저절로 사라지게
        c["logs"].put_retention_policy(logGroupName=n, retentionInDays=LOG_RETENTION_DAYS)


# ---------------------------------------------------------------- 진입점

def _start(clients):
    acct = clients["sts"].get_caller_identity()["Account"]
    roles = [n for n in LEGACY["iam-role"] if not _excluded(n, "iam-role")]
    return acct, {"policies": _legacy_policy_arns(clients, roles)}


def _exists(kind, c, acct, n):
    try:
        return _probe(kind, c, acct, n)
    except ClientError as e:
        if _gone(e):
            return False
        raise


def plan(clients):
    """(종류, 이름, 있음) 목록. 계정 ID 는 <acct> 로 가린다. 쓰기 호출은 하지 않는다."""
    acct, ctx = _start(clients)
    return [(k, n.replace(acct, "<acct>"), _exists(k, clients, acct, n))
            for k in ORDER for n in _names(k, clients, acct, ctx)]


def execute(clients, sleep=time.sleep, log=print):
    acct, ctx = _start(clients)
    for kind in ORDER:  # 종류마다 이름을 그때 읽는다(테이블 뒤의 백업처럼 앞 단계 결과에 달린 것이 있다)
        for n in _names(kind, clients, acct, ctx):
            if not _exists(kind, clients, acct, n):
                continue
            log(f"{kind}  {n.replace(acct, '<acct>')}")
            _quiet(_remove, kind=kind, c=clients, acct=acct, n=n, sleep=sleep)


def make_clients():
    names = {"lambda": "lambda", "stepfunctions": "stepfunctions", "sqs": "sqs", "scheduler": "scheduler",
             "events": "events", "cloudwatch": "cloudwatch", "sns": "sns", "ecr": "ecr", "dynamodb": "dynamodb",
             "s3": "s3", "ssm": "ssm", "ecs": "ecs", "cloudformation": "cloudformation", "logs": "logs",
             "sts": "sts", "iam": "iam", "cloudfront": "cloudfront"}
    return {k: boto3.client(v, region_name=REGION) for k, v in names.items()}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--execute", action="store_true", help="목록만 보이지 않고 실제로 지운다")
    args = ap.parse_args(argv)
    clients = make_clients()
    if args.execute:
        execute(clients)
        return
    rows = plan(clients)
    for kind, name, exists in rows:
        print(f"{kind:<20} {name}  {'있음' if exists else '없음'}")
    print(f"합계 {len(rows)}개 중 남아 있는 것 {sum(e for _, _, e in rows)}개 (--execute 로 지움)")


if __name__ == "__main__":
    main()
