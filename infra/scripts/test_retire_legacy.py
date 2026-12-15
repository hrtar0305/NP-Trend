import unittest

from botocore.exceptions import ClientError

import retire_legacy as r

ACCT = "111111111111"
WRITE = ("delete_", "remove_", "detach_", "put_", "update_", "create_", "deregister_")


def _missing():
    return ClientError({"Error": {"Code": "ResourceNotFoundException", "Message": "x"}}, "op")


class Fake:
    """서비스 하나. handlers 에 없는 메서드는 호출만 기록하고 {} 를 돌려준다. 쓰기 메서드는 writes=False 면 오류."""

    def __init__(self, svc, log, handlers, writes=True):
        self.svc, self.log, self.h, self.writes = svc, log, handlers, writes

    def __getattr__(self, name):
        def call(**kw):
            if name.startswith(WRITE) and not self.writes:
                raise AssertionError(f"dry-run 이 쓰기 호출: {self.svc}.{name}")
            self.log.append((self.svc, name, kw))
            h = self.h.get(name)
            return h(**kw) if h else {}
        return call

    def get_waiter(self, name):
        log, svc = self.log, self.svc

        class W:
            def wait(self, **kw):
                log.append((svc, "wait:" + name, kw))
        return W()


def make(writes=True, missing=(), handlers=None, protected=True, backups=None, log_retention=None):
    """있는 척하는 계정. missing 에 든 이름은 없는 것으로 답한다."""
    log, h = [], handlers or {}

    def probe(key):
        def f(**kw):
            v = next(iter(kw.values()))
            v = v[0] if isinstance(v, list) else v
            if any(m in str(v) for m in missing):
                raise _missing()
            return {"ETag": "e1", "taskDefinition": {"status": "ACTIVE"}, "QueueUrl": "u/" + str(v)}
        return f

    p = probe(None)
    svc_h = {
        "sts": {"get_caller_identity": lambda: {"Account": ACCT}},
        "lambda": {"get_function": p, "list_event_source_mappings": lambda **kw: {"EventSourceMappings": [{"UUID": "m1"}]}},
        "stepfunctions": {"describe_state_machine": p},
        "sqs": {"get_queue_url": p},
        "scheduler": {"get_schedule": p},
        "events": {"describe_rule": p, "list_targets_by_rule": lambda **kw: {"Targets": [{"Id": "t1"}]}},
        "cloudwatch": {"describe_alarms": lambda **kw: {"MetricAlarms": [{}]}},
        "sns": {"get_topic_attributes": p},
        "ecr": {"describe_repositories": p},
        "dynamodb": {
            "describe_table": lambda **kw: (p(**kw), {"Table": {"DeletionProtectionEnabled": protected}})[1],
            "create_backup": lambda **kw: {"BackupDetails": {"BackupArn": "arn:bk"}},
            "describe_backup": lambda **kw: {"BackupDescription": {"BackupDetails": {"BackupStatus": "AVAILABLE"}}},
            "list_backups": lambda **kw: {"BackupSummaries": backups if backups is not None else [
                {"BackupName": "pre-migration-1", "BackupArn": "arn:pre", "BackupStatus": "AVAILABLE"},
                {"BackupName": "final-2026-12-16", "BackupArn": "arn:final", "BackupStatus": "AVAILABLE"}]},
        },
        "s3": {"head_bucket": p, "list_object_versions": _versions()},
        "ssm": {"get_parameter": p, "get_parameters_by_path": lambda **kw: {"Parameters": [
            {"Name": "/NP-Trend/Contest2025/LastCheckedID"}, {"Name": "/NP-Trend/Contest2025/kei-health-x"}]}},
        "cloudfront": {"describe_function": lambda **kw: (p(**kw), {"ETag": "live-etag" if kw.get("Stage") == "LIVE" else "dev-etag"})[1],
                       "get_origin_access_control": p},
        "ecs": {"describe_task_definition": p, "describe_clusters": lambda **kw: {"clusters": [{"status": "ACTIVE"}]}},
        "cloudformation": {"describe_stacks": p},
        "iam": {
            "get_role": p,
            "get_policy": lambda **kw: (p(**kw), {"Policy": {"AttachmentCount": 0}})[1],
            "list_attached_role_policies": lambda **kw: {"AttachedPolicies": [
                {"PolicyArn": "arn:aws:iam::aws:policy/Basic"}, {"PolicyArn": f"arn:aws:iam::{ACCT}:policy/old-{kw['RoleName'][:3]}"}]},
            "list_role_policies": lambda **kw: {"PolicyNames": ["inline1"]},
            "list_instance_profiles_for_role": lambda **kw: {"InstanceProfiles": [{"InstanceProfileName": "ip1"}]},
            "list_policy_versions": lambda **kw: {"Versions": [{"VersionId": "v1", "IsDefaultVersion": False},
                                                              {"VersionId": "v2", "IsDefaultVersion": True}]},
        },
        "logs": {"describe_log_groups": log_retention or (lambda logGroupNamePrefix: {"logGroups": [{"logGroupName": logGroupNamePrefix}]})},
    }
    for k, v in h.items():
        svc_h[k[0]][k[1]] = v
    return {s: Fake(s, log, m, writes) for s, m in svc_h.items()}, log


def _versions():
    state = {"n": 0}

    def f(**kw):
        state["n"] += 1
        if state["n"] > 1:
            return {}
        return {"Versions": [{"Key": "a", "VersionId": "1"}], "DeleteMarkers": [{"Key": "a", "VersionId": "2"}]}
    return f


def methods(log, *names):
    return [(s, m) for s, m, _ in log if m in names]


class RetireLegacy(unittest.TestCase):
    def test_dry_run_deletes_nothing(self):
        c, log = make(writes=False)
        rows = r.plan(c)
        self.assertTrue(rows)
        self.assertTrue(all(e for _, _, e in rows if _ != "log-retention"))
        self.assertFalse([1 for _, m, _ in log if m.startswith(WRITE)])

    def test_plan_masks_account(self):
        c, _ = make()
        names = [n for _, n, _ in r.plan(c)]
        self.assertIn("readerboard-migration-<acct>", names)
        self.assertFalse([n for n in names if ACCT in n])

    def test_never_touches_kei_health(self):
        # 목록으로 찾아낸 SSM 이름에 섞여 들어와도 제외
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        self.assertFalse([1 for _, _, kw in log if "kei-health" in str(kw)])
        self.assertIn("/NP-Trend/Contest2025/LastCheckedID", [n for k, n, _ in r.plan(c) if k == "ssm"])

    def test_kei_health_excluded_everywhere(self):
        self.assertTrue(r._excluded("kei-health-api", "lambda"))
        self.assertTrue(r._excluded("/aws/lambda/KEI-HEALTH-x", "log-retention"))

    def test_old_log_groups_get_retention_not_deleted(self):
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        self.assertEqual(methods(log, "delete_log_group"), [])
        puts = [kw for s, m, kw in log if m == "put_retention_policy"]
        self.assertEqual(len(puts), len(r.LEGACY["log-retention"]))
        self.assertEqual({k["retentionInDays"] for k in puts}, {365})
        self.assertEqual(len({k["logGroupName"] for k in puts}), len(puts))

    def test_log_group_already_365_is_done(self):
        c, log = make(log_retention=lambda logGroupNamePrefix: {"logGroups": [
            {"logGroupName": logGroupNamePrefix, "retentionInDays": 365}]})
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        self.assertEqual(methods(log, "put_retention_policy"), [])

    def test_waf_never_listed(self):
        names = " ".join(n for v in r.LEGACY.values() for n in v)
        self.assertNotIn("web-plan", names)
        self.assertNotIn("wafv2", " ".join(make()[0]))

    def test_readerboard_ecr_never_a_target(self):
        self.assertTrue(r._excluded("readerboard/crawler", "ecr"))
        self.assertTrue(r._excluded("readerboard/contest-2026-parser", "ecr"))
        self.assertEqual(r.LEGACY["ecr"], ["np-trend/crawler", "novelflow/contest-2026", "np-trend/contest2025"])
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        repos = [kw["repositoryName"] for s, m, kw in log if m == "delete_repository"]
        self.assertEqual(repos, r.LEGACY["ecr"])
        self.assertTrue(all(kw["force"] for s, m, kw in log if m == "delete_repository"))

    def test_table_delete_order(self):
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        want = ["create_backup", "describe_backup", "describe_table", "update_table", "wait:table_exists", "delete_table"]
        seq = [m for s, m, kw in log if s == "dynamodb" and m in want]
        self.assertEqual(seq[seq.index("create_backup"):][:6], want)
        upd = [kw for s, m, kw in log if m == "update_table"][0]
        self.assertIs(upd["DeletionProtectionEnabled"], False)

    def test_table_waits_for_backup_available(self):
        states = iter(["CREATING", "CREATING", "AVAILABLE"])
        sleeps = []
        c, log = make(handlers={("dynamodb", "describe_backup"):
                                lambda **kw: {"BackupDescription": {"BackupDetails": {"BackupStatus": next(states, "AVAILABLE")}}}})
        r._remove_table(c, "NovelRanks", sleeps.append)
        self.assertEqual(len(sleeps), 2)
        order = [m for s, m, kw in log]
        self.assertLess(order.index("describe_backup"), order.index("delete_table"))

    def test_pre_migration_backups_removed(self):
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        order = [m for s, m, kw in log if m in ("delete_table", "delete_backup")]
        self.assertEqual(order[-1], "delete_backup")
        self.assertEqual({kw["BackupArn"] for s, m, kw in log if m == "delete_backup"}, {"arn:pre"})

    def test_pre_migration_kept_without_final(self):
        c, log = make(backups=[{"BackupName": "pre-migration-1", "BackupArn": "arn:pre", "BackupStatus": "AVAILABLE"}])
        r._remove_backup(c, "NovelRanks/pre-migration-1")
        self.assertEqual(methods(log, "delete_backup"), [])

    def test_bucket_versions_then_bucket(self):
        c, log = make()
        r._remove_bucket(c, "b")
        deletes = [kw for s, m, kw in log if m == "delete_objects"]
        self.assertEqual(len(deletes[0]["Delete"]["Objects"]), 2)  # 버전 + 삭제 표시
        order = [m for s, m, kw in log if m in ("delete_objects", "delete_bucket")]
        self.assertEqual(order, ["delete_objects", "delete_bucket"])

    def test_missing_resources_are_skipped(self):
        c, log = make(missing=("np-trend", "novelflow", "NovelRanks"))
        rows = r.plan(c)
        self.assertFalse([1 for k, n, e in rows if e and (k in ("lambda", "queue") or n == "NovelRanks")])
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        self.assertEqual(methods(log, "delete_function", "delete_queue"), [])
        self.assertNotIn("NovelRanks", [kw.get("TableName") for s, m, kw in log if m == "create_backup"])

    def test_lambda_esm_deleted_before_function(self):
        c, log = make()
        r._remove("lambda", c, ACCT, "np-trend-algolia-updater", None)
        order = [m for s, m, kw in log if m in ("delete_event_source_mapping", "delete_function")]
        self.assertEqual(order, ["delete_event_source_mapping", "delete_function"])

    def test_role_cleanup_then_policy_versions(self):
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        order = [m for s, m, kw in log if s == "iam" and m.startswith(WRITE)]
        self.assertLess(order.index("detach_role_policy"), order.index("delete_role"))
        self.assertIn("remove_role_from_instance_profile", order)
        self.assertLess(max(i for i, m in enumerate(order) if m == "delete_role"), order.index("delete_policy"))
        self.assertLess(order.index("delete_policy_version"), order.index("delete_policy"))
        # AWS 관리형 정책은 정책 삭제 대상이 아니다
        self.assertFalse([kw for s, m, kw in log if m == "delete_policy" and "iam::aws:" in kw["PolicyArn"]])

    def test_execute_order(self):
        c, log = make()
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        first = {}
        for i, (s, m, kw) in enumerate(log):
            first.setdefault(m, i)
        chain = ["delete_schedule", "delete_rule", "delete_state_machine", "delete_function", "delete_queue",
                 "delete_alarms", "delete_topic", "delete_repository", "delete_table", "delete_bucket",
                 "delete_parameter", "delete_function", "delete_origin_access_control", "deregister_task_definition",
                 "delete_stack", "delete_cluster", "delete_role", "put_retention_policy"]
        idx = [first[m] for m in dict.fromkeys(chain)]
        self.assertEqual(idx, sorted(idx))

    def test_legacy_counts(self):
        L = r.LEGACY
        self.assertEqual([len(L[k]) for k in ("lambda", "state-machine", "queue", "schedule", "rule", "alarm", "sns-topic",
                                              "ecr", "table")], [18, 4, 5, 6, 2, 5, 1, 3, 4])
        self.assertEqual(len([b for b in L["bucket"] if "migration" not in b]), 5)
        self.assertEqual(len(L["ssm"]), 4)
        self.assertEqual(len(L["iam-policy"]), 6)
        self.assertFalse([n for v in L.values() for n in v if n.startswith("readerboard-") and "migration" not in n])

    def test_kei_health_policy_never_detached_or_deleted(self):
        c, log = make(handlers={("iam", "list_attached_role_policies"): lambda **kw: {"AttachedPolicies": [
            {"PolicyArn": f"arn:aws:iam::{ACCT}:policy/kei-health-x"}, {"PolicyArn": f"arn:aws:iam::{ACCT}:policy/readerboard-boundary"},
            {"PolicyArn": f"arn:aws:iam::{ACCT}:policy/old"}]}})
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        touched = [kw["PolicyArn"] for s, m, kw in log if m in ("detach_role_policy", "delete_policy", "delete_policy_version")]
        self.assertFalse([a for a in touched if "kei-health" in a or "readerboard" in a])
        self.assertIn(f"arn:aws:iam::{ACCT}:policy/old", touched)
        self.assertNotIn("kei-health", " ".join(n for k, n, e in r.plan(c) if k == "iam-policy"))

    def test_explicit_unattached_policies_listed_with_arn(self):
        c, _ = make()
        names = [n for k, n, e in r.plan(c) if k == "iam-policy"]
        self.assertIn("arn:aws:iam::<acct>:policy/service-role/XRayAccessPolicy-7998631b-7a4d-4e28-99a6-defa8ad8c78e", names)

    def test_policy_still_attached_elsewhere_is_kept(self):
        c, log = make(handlers={("iam", "get_policy"): lambda **kw: {"Policy": {"AttachmentCount": 1}}})
        r._remove_policy(c, f"arn:aws:iam::{ACCT}:policy/old")
        self.assertEqual(methods(log, "delete_policy", "delete_policy_version"), [])

    def test_missing_cloudfront_function_is_gone(self):
        e = ClientError({"Error": {"Code": "NoSuchFunctionExists", "Message": "x"}}, "DescribeFunction")
        c, log = make(handlers={("cloudfront", "describe_function"): lambda **kw: (_ for _ in ()).throw(e)})
        self.assertFalse([1 for k, n, ex in r.plan(c) if k == "cloudfront-function" and ex])
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        self.assertEqual(methods(log, "delete_function"), [("lambda", "delete_function")] * 18)

    def test_cloudfront_delete_uses_development_etag(self):
        c, log = make()
        r._remove("cloudfront-function", c, ACCT, "novelflow-spa-rewrite", None)
        self.assertEqual([kw["IfMatch"] for s, m, kw in log if m == "delete_function"], ["dev-etag"])
        self.assertNotIn("LIVE", [kw.get("Stage") for s, m, kw in log])

    def test_invalid_parameter_is_not_swallowed(self):
        e = ClientError({"Error": {"Code": "InvalidParameterException", "Message": "x"}}, "PutRetentionPolicy")
        c, _ = make(handlers={("logs", "put_retention_policy"): lambda **kw: (_ for _ in ()).throw(e)})
        with self.assertRaises(ClientError):
            r.execute(c, sleep=lambda s: None, log=lambda *_: None)

    def test_backup_wait_times_out_and_keeps_table(self):
        sleeps = []
        c, log = make(handlers={("dynamodb", "describe_backup"):
                                lambda **kw: {"BackupDescription": {"BackupDetails": {"BackupStatus": "CREATING"}}}})
        with self.assertRaises(RuntimeError):
            r._remove_table(c, "NovelRanks", sleeps.append)
        self.assertEqual(len(sleeps), r.BACKUP_POLLS)
        self.assertEqual(methods(log, "delete_table"), [])

    def test_backup_deleted_status_raises(self):
        c, log = make(handlers={("dynamodb", "describe_backup"):
                                lambda **kw: {"BackupDescription": {"BackupDetails": {"BackupStatus": "DELETED"}}}})
        with self.assertRaises(RuntimeError):
            r._remove_table(c, "NovelRanks", lambda s: None)
        self.assertEqual(methods(log, "delete_table"), [])

    def test_stack_deleted_and_awaited_before_cluster(self):
        c, log = make(handlers={("ecs", "describe_clusters"): lambda **kw: {"clusters": [{"status": "INACTIVE"}]}})
        r.execute(c, sleep=lambda s: None, log=lambda *_: None)
        order = [m for s, m, kw in log if m in ("delete_stack", "wait:stack_delete_complete", "delete_cluster")]
        self.assertEqual(order, ["delete_stack", "wait:stack_delete_complete"])


if __name__ == "__main__":
    unittest.main()
