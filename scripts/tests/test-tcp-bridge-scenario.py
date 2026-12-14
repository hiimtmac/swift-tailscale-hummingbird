#!/usr/bin/env python3
"""Keep the tcp-bridge runtime exceptions distinct from a passing interop result."""
import io
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

# This adapter's scenario, registered through the core's harness (SWIFT_TAILSCALE_CORE,
# set by `make tooling-test`, or the sibling checkout).
SCRIPTS = Path(__file__).resolve().parents[1]
CORE = Path(os.environ.get('SWIFT_TAILSCALE_CORE') or SCRIPTS.parents[1] / 'swift-tailscale')
sys.path[:0] = [str(CORE / 'scripts/interop'), str(CORE / 'scripts')]

import live  # noqa: E402

live.load_scenario_modules(str(SCRIPTS / 'interop_tcp_bridge.py'))
bridge = sys.modules['interop_tcp_bridge']


class ContinuationSkipTests(unittest.TestCase):
    report = ('Test integration() skipped: "swiftlang/swift#93179: live relay continuation-runtime exception"\n'
              'Test run with 1 test in 1 suite passed')

    def test_only_relay_accepts_the_specific_exception(self):
        self.assertTrue(bridge.continuation_skip(self.report, 'relay'))
        self.assertFalse(bridge.continuation_skip(self.report, 'direct'))

    def test_empty_unknown_or_multiple_selection_is_not_a_pass(self):
        for report in ['', 'with 1 test skipped', self.report.replace('with 1 test ', 'with 2 tests ')]:
            with self.subTest(report=report):
                self.assertFalse(bridge.continuation_skip(report, 'relay'))

    def test_failure_or_sanitizer_warning_is_not_hidden(self):
        for suffix in ['\n✘ Unexpected failure', '\nWARNING: ThreadSanitizer: data race']:
            self.assertFalse(bridge.continuation_skip(self.report + suffix, 'relay'))


class DiagnosticControlTests(unittest.TestCase):
    def test_bridge_pass_distinguishes_subscenario_from_definition_skips(self):
        report = 'Shared HTTP clients skipped: recorded exception\nTest run with 1 test in 1 suite passed'
        self.assertTrue(bridge.bridge_test_passed(report))
        for invalid in ['', report.replace('with 1 test ', 'with 2 tests '),
                        'Test integration() skipped\n' + report,
                        report + '\nWARNING: ThreadSanitizer: data race', report + '\n✘ failure']:
            self.assertFalse(bridge.bridge_test_passed(invalid))

    def test_http_subscenario_exception_requires_exact_unaccepted_marker(self):
        reason = 'Linux arm64 Swift 6.4.1-6.4.3 proxy Mutex TSan report'
        marker = {'status': 'skipped', 'accepted': False, 'reason': reason}
        report = 'Shared HTTP clients skipped: ' + reason
        self.assertTrue(bridge.http_composition_skip(marker, report))
        for invalid in [{}, dict(marker, accepted=True), dict(marker, reason='other finding'),
                        dict(marker, shared_clients=True)]:
            self.assertFalse(bridge.http_composition_skip(invalid, report))
        for invalid in ['', report + '\nWARNING: ThreadSanitizer: data race', report + '\n✘ failure']:
            self.assertFalse(bridge.http_composition_skip(marker, invalid))

    def test_grpc_exception_rejects_unrelated_skips_and_sanitizer_failures(self):
        report = ('Independent gRPC clients share a running node and event-loop group skipped: '
                  'gRPC provider state TSan reports on Linux arm64 Swift 6.4.1-6.4.3\n'
                  'Test run with 1 test in 1 suite passed')
        self.assertTrue(bridge.grpc_provider_skip(report))
        for invalid in [report + 'WARNING: ThreadSanitizer', report + '✘ failure',
                        report.replace('with 1 test ', 'with 2 tests '),
                        report.replace('gRPC provider state TSan reports', 'unexpected runtime skip')]:
            self.assertFalse(bridge.grpc_provider_skip(invalid))

    def test_http_diagnostics_require_bounded_samples_and_http_mode(self):
        for arguments in [['--http-samples', '0'], ['--http-samples', '257'],
                          ['--http-samples', '10'], ['--http-fast-only'], ['--perf'],
                          ['--application', '--trace'], ['--application', '--http-performance'],
                          ['--grpc-runner', 'not-selected-without-application']]:
            with self.subTest(arguments=arguments), mock.patch.object(sys, 'stderr', io.StringIO()), \
                    self.assertRaises(SystemExit) as failure:
                live.main(['run', 'tcp-bridge', *arguments])
            self.assertEqual(failure.exception.code, 2)

    def test_profiler_cleanup_preserves_the_initiating_process_failure(self):
        process = mock.Mock(pid=42, returncode=7)
        process.poll.return_value = 7
        profiler = mock.Mock()
        profiler.wait.side_effect = subprocess.TimeoutExpired('perf', 20)
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(subprocess, 'Popen', side_effect=[process, profiler]), \
                self.assertRaises(subprocess.CalledProcessError) as failure:
            bridge.run_observed(['fixture'], {'SWIFT_TAILSCALE_BRIDGE_PROFILE': '1'}, io.StringIO(), Path(directory) / 'process.json')
        self.assertEqual(failure.exception.returncode, 7)
        self.assertIn('Profiler cleanup also failed', failure.exception.__notes__[0])


if __name__ == '__main__':
    unittest.main()
