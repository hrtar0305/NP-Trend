"""discord_notify 점검 — `cd utils && python -m unittest test_discord_notify` (AWS · 네트워크 호출 없음)."""
import os
import sys
import unittest
from unittest import mock

os.environ.update({'DISCORD_WEBHOOK_PARAM': '/readerboard/test/webhook', 'CONTEST_2026_TABLE': 'TestContestTable'})
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import discord_notify as D


def _fake_boto3(get_parameter):
    ssm = mock.Mock(get_parameter=get_parameter)
    return mock.patch.dict(sys.modules, {'boto3': mock.Mock(client=mock.Mock(return_value=ssm))})


def _failed(sm):
    return {'source': 'aws.states', 'detail-type': 'Step Functions Execution Status Change',
            'detail': {'stateMachineArn': f'arn:aws:states:ap-northeast-2:123456789012:stateMachine:{sm}',
                       'status': 'FAILED', 'name': 'run', 'executionArn': 'arn:x', 'startDate': 1796000000000}}


class Webhook(unittest.TestCase):
    def setUp(self):
        D.webhook_url.cache_clear()

    def test_webhook_read_once_and_cached(self):
        get = mock.Mock(return_value={'Parameter': {'Value': 'https://example.invalid/hook'}})
        with _fake_boto3(get):
            self.assertEqual(D.webhook_url(), 'https://example.invalid/hook')
            D.webhook_url()
        get.assert_called_once_with(Name='/readerboard/test/webhook', WithDecryption=True)

    def test_webhook_read_failure_raises(self):
        with _fake_boto3(mock.Mock(side_effect=RuntimeError('denied'))):
            with self.assertRaises(RuntimeError):
                D.post('hi', False)   # 전송까지 가지 못하고 예외 — 성공으로 끝나지 않는다


class Names(unittest.TestCase):
    def test_new_state_machine_label(self):
        notice, _ = D.build_message(_failed('readerboard-daily'))
        self.assertEqual(notice['pipeline'], '데일리 랭킹')
        self.assertIn('데일리 랭킹', D.build_embed(notice)['title'])
        self.assertEqual(D.build_message(_failed('readerboard-contest-2026'))[0]['pipeline'], '2026 공모전')

    def test_new_alarm_names_known(self):
        for n in ('readerboard-daily-no-success-26h', 'readerboard-daily-schedule-dlq', 'readerboard-daily-ingest-errors',
                  'readerboard-contest-2026-no-success-26h', 'readerboard-contest-2026-collector-errors'):
            self.assertIn(n, D.ALARMS)
            self.assertNotIn('np-trend', ' '.join(D.ALARMS[n]).lower())
            self.assertNotIn('novelflow', ' '.join(D.ALARMS[n]).lower())

    def test_legacy_names_gone(self):
        for n in ('NpTrendCrawlerWorkflow', 'NpTrendContestDataPipelineMainWorkflow', 'NovelFlowContest2026DMapWorkflow'):
            self.assertNotIn(n, D.PIPELINES)
        for n in ('novelflow-daily-no-success-26h', 'novelflow-contest-no-success-26h', 'np-trend-crawler-dlq-alarm',
                  'novelflow-contest-2026-no-success-26h', 'novelflow-contest-2026-collector-errors',
                  'novelflow-daily-ingestion-errors'):
            self.assertNotIn(n, D.ALARMS)
        self.assertIn('readerboard-daily', D.PIPELINES)
        self.assertIn('readerboard-contest-2026', D.PIPELINES)

    def test_run_lock_help_uses_table_env(self):
        self.assertTrue(any('`TestContestTable` 테이블' in a for *_, a in D.ERROR_CASES))


if __name__ == '__main__':
    unittest.main()
