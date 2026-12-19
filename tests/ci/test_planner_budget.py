import json
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from scripts.ai.planner_eval import EvaluationBudget, openai_post


class PlannerBudgetTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / 'budget'
        self.path.write_text('today-eval-v1 500\n')

    def call(self):
        return openai_post('synthetic', '/v1/decisions', {'model': 'gpt-6-luna'}, EvaluationBudget(self.path))

    @patch('scripts.ai.planner_eval.urllib.request.urlopen')
    def test_success_debits_shared_balance_across_runs(self, send):
        usage = {'input_tokens': 501, 'output_tokens': 0,
                 'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0}}
        send.return_value.__enter__.return_value.read.return_value = json.dumps({'usage': usage}).encode()
        for _ in range(5):
            self.call()
        with self.assertRaises(RuntimeError):
            self.call()
        self.assertEqual(send.call_count, 5)

    @patch('scripts.ai.planner_eval.urllib.request.urlopen')
    def test_missing_usage_keeps_reservation(self, send):
        send.return_value.__enter__.return_value.read.return_value = b'{}'
        with self.assertRaises(ValueError):
            self.call()
        with self.assertRaises(RuntimeError):
            self.call()
        send.assert_called_once()

    @patch('scripts.ai.planner_eval.urllib.request.urlopen', side_effect=TimeoutError)
    def test_overlapping_workers_cannot_spend_the_same_balance(self, send):
        with ThreadPoolExecutor(max_workers=4) as pool:
            pending = [pool.submit(self.call) for _ in range(4)]
        self.assertCountEqual([type(f.exception()) for f in pending], [TimeoutError] + [RuntimeError] * 3)
        send.assert_called_once()

    @patch('scripts.ai.planner_eval.urllib.request.urlopen')
    def test_invalid_ledger_and_insufficient_output_allowance_stop_before_dispatch(self, send):
        with self.assertRaises(RuntimeError):
            openai_post('synthetic', '/v1/responses', {'model': 'gpt-6-luna', 'max_output_tokens': 4096},
                        EvaluationBudget(self.path))
        for contents in ('', '500\n', 'today-eval-v1 500\n-2'):
            self.path.write_text(contents)
            with self.assertRaises(ValueError):
                self.call()
        send.assert_not_called()

    @patch('scripts.ai.planner_eval.urllib.request.urlopen')
    def test_responses_accounts_for_both_cache_durations_and_output(self, send):
        self.path.write_text('today-eval-v1 10000\n')
        usage = {'input_tokens': 1000, 'output_tokens': 200, 'input_tokens_details': {
            'cached_tokens': 100, 'cache_write_tokens': 300,
            'cache_write_tokens_details': {'ttl_30m_tokens': 200, 'ttl_12h_tokens': 100}}}
        send.return_value.__enter__.return_value.read.return_value = json.dumps({'usage': usage}).encode()
        openai_post('synthetic', '/v1/responses', {'model': 'gpt-6-luna', 'max_output_tokens': 4096},
                    EvaluationBudget(self.path))
        self.assertEqual(sum(map(int, self.path.read_text().splitlines()[1:])), -211)
