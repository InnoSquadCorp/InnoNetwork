"""A best-effort nightly smoke must run, or its run must say that it did not."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
# Like curl 8.7.1 on the macOS runner, this one speaks neither ws nor wss.
CURL = '''#!/bin/bash
url="${@: -1}"
printf '%s\\n' "$url" >> "$URL_LOG"
[[ "$url" =~ ^https?:// ]] || { echo "unsupported protocol: $url" >&2; exit 1; }
'''


class NightlyLiveSmokeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jobs = json.loads(subprocess.check_output(['ruby', '-ryaml', '-rjson', '-e',
            'puts YAML.safe_load(File.read(ARGV[0]), aliases: false).to_json',
            str(ROOT / '.github/workflows/nightly-live.yml')], text=True))['jobs']

    def run_step(self, step, directory, environment):
        path = directory + ':' + os.environ['PATH']
        return subprocess.run(['bash', '-c', step['run']], cwd=directory, capture_output=True, text=True,
                              env=dict(os.environ, PATH=path, **environment))

    def test_endpoint_check_asks_the_smoke_host_over_a_supported_protocol(self):
        for job, variable, url, asked in [
                ('websocket', 'INNONETWORK_WEBSOCKET_SMOKE_URL', 'wss://echo.example.test/raw', 'https://echo.example.test/raw'),
                ('openapi', 'INNONETWORK_OPENAPI_SMOKE_BASE_URL', 'https://api.example.test', 'https://api.example.test')]:
            with self.subTest(job=job), tempfile.TemporaryDirectory() as directory:
                curl = Path(directory) / 'curl'
                curl.write_text(CURL)
                curl.chmod(0o755)
                log = Path(directory) / 'urls'
                endpoint = next(s for s in self.jobs[job]['steps'] if s.get('id') == 'endpoint')
                result = self.run_step(endpoint, directory, {'URL_LOG': str(log), variable: url})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(log.read_text().splitlines(), [asked])

    def test_every_best_effort_smoke_reports_a_run_without_a_pass(self):
        best_effort = {name: job['steps'] for name, job in self.jobs.items()
                       if any('continue-on-error' in step for step in job['steps'])}
        self.assertEqual(set(best_effort), {'websocket', 'openapi'})
        for name, steps in best_effort.items():
            with self.subTest(job=name), tempfile.TemporaryDirectory() as directory:
                endpoint, smoke, report = steps[-3:]
                self.assertEqual((endpoint['id'], smoke['id']), ('endpoint', 'smoke'))
                # Neither an outage nor a failed smoke may fail the job.
                for step in (endpoint, smoke):
                    self.assertIs(step.get('continue-on-error'), True, step['name'])
                self.assertEqual(smoke['if'], "steps.endpoint.outcome == 'success'")
                # `outcome` keeps the failure that continue-on-error removes
                # from `conclusion`, and `skipped` for a smoke that never ran.
                self.assertEqual(report['if'], "${{ !cancelled() && steps.smoke.outcome != 'success' }}")
                self.assertEqual(report['env'], {'ENDPOINT_OUTCOME': '${{ steps.endpoint.outcome }}',
                                                 'SMOKE_OUTCOME': '${{ steps.smoke.outcome }}'})
                summary = Path(directory) / 'summary'
                result = self.run_step(report, directory, {
                    'GITHUB_STEP_SUMMARY': str(summary), 'ENDPOINT_OUTCOME': 'failure', 'SMOKE_OUTCOME': 'skipped'})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(result.stdout.startswith('::warning '), result.stdout)
                for text in (result.stdout, summary.read_text()):
                    self.assertIn('endpoint check: failure, smoke: skipped', text)
