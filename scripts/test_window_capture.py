"""Low-cost checks for target scoping and recording protocol validation."""
import unittest
import queue
import json
import tempfile
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
from pathlib import Path

import window_capture
from window_capture import (Recording, validate_target, capture_png, CaptureError,
                            ensure_helper, parse_probe, probe_arguments)


class WindowCaptureTests(unittest.TestCase):
    def test_invalid_handle_is_rejected_before_capture(self):
        with self.assertRaisesRegex(ValueError, "Invalid window handle"):
            validate_target(0, 1234)

    def test_failed_target_validation_does_not_launch_capture(self):
        recording = Recording(Path('unused.mp4'), hwnd=1, process_id=2,
                              helper=Path('unused.exe'))
        with patch('window_capture.validate_target', side_effect=ValueError('wrong PID')):
            with patch('window_capture.subprocess.Popen') as process:
                with self.assertRaisesRegex(ValueError, 'wrong PID'):
                    recording.start()
                process.assert_not_called()

    def test_invalid_first_frame_metadata_stops_owned_capture(self):
        recording = Recording(Path('unused.mp4'), hwnd=1, process_id=2,
                              helper=Path('unused.exe'))
        with patch('window_capture.validate_target'):
            with patch('window_capture.subprocess.Popen') as spawn:
                process = spawn.return_value
                process.stderr.readline.return_value = b'not-json\n'
                with self.assertRaisesRegex(RuntimeError, 'did not start'):
                    recording.start()
                process.kill.assert_called_once()
                process.wait.assert_called_once()
                spawn.assert_called_once()

    def test_first_frame_timeout_stops_owned_capture(self):
        recording = Recording(Path('unused.mp4'), hwnd=1, process_id=2,
                              helper=Path('unused.exe'))
        with patch('window_capture.validate_target'):
            with patch('window_capture.subprocess.Popen') as spawn:
                with patch('window_capture.queue.Queue') as queues:
                    queues.return_value.get.side_effect = queue.Empty
                    with self.assertRaisesRegex(TimeoutError, '15 seconds'):
                        recording.start()
                spawn.return_value.kill.assert_called_once()
                spawn.return_value.wait.assert_called_once()

    def test_strict_capture_retains_failure_diagnostics_without_success(self):
        details = {'error': 'capture_not_presented', 'message': 'Timed out waiting for the requested presented frame',
                   'probeMatched': False, 'diagnosticOnly': True,
                   'frame': {'frameStatus': 'uniform_client'},
                   'environment': {'displayState': 'off'}}
        probe = {'token': 1, 'pixelRatio': 1.5,
                 'rect': {'x': 10, 'y': 20, 'width': 128, 'height': 8}}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            child = root/'child'
            child.mkdir()
            # Always exercise normalization, even on hosts without 8.3 aliases.
            for output in (root/'window.png', child/'..'/'window.png'):
                with self.subTest(output=str(output)), patch('window_capture.validate_target'):
                    with patch('window_capture.subprocess.run') as run:
                        run.return_value.returncode = 1
                        run.return_value.stderr = json.dumps(details)
                        with self.assertRaises(CaptureError) as raised:
                            capture_png(output, hwnd=1, process_id=2, helper=Path('unused.exe'), probe=probe)
                        self.assertEqual(raised.exception.diagnostics, details)
                        self.assertFalse(output.exists())
                        args = run.call_args.args[0]
                        self.assertIn('--probe', args)
                        self.assertIn('--diagnostic-png', args)
                        diagnostic = Path(args[args.index('--diagnostic-png') + 1])
                        expected = output.with_name('window.failed-native.png')
                        self.assertEqual(diagnostic.resolve(), expected.resolve())

    def test_recording_retains_structured_start_failure_before_encoding(self):
        details = {'error': 'capture_not_presented', 'message': 'Not presented',
                   'probeMatched': False, 'environment': {'displayState': 'off'}}
        recording = Recording(Path('unused.mp4'), hwnd=1, process_id=2,
                              helper=Path('unused.exe'))
        with patch('window_capture.validate_target'):
            with patch('window_capture.subprocess.Popen') as spawn:
                process = spawn.return_value
                process.stderr.readline.return_value = json.dumps(details).encode() + b'\n'
                with self.assertRaises(CaptureError) as raised:
                    recording.start()
                self.assertEqual(raised.exception.diagnostics, details)
                self.assertIsNone(recording.encoder)
                process.kill.assert_called_once()
                process.wait.assert_called_once()
                spawn.assert_called_once()

    def test_failed_capture_removes_stale_outputs(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)/'window.png'
            diagnostic = output.with_name('window.failed-native.png')
            output.write_bytes(b'old success')
            diagnostic.write_bytes(b'old failure')
            with patch('window_capture.validate_target'):
                with patch('window_capture.subprocess.run') as run:
                    run.return_value.returncode = 1
                    run.return_value.stderr = 'PrintWindow failed'
                    with self.assertRaises(CaptureError):
                        capture_png(output, hwnd=1, process_id=2, helper=Path('unused.exe'))
            self.assertFalse(output.exists())
            self.assertFalse(diagnostic.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_successful_capture_is_published_atomically(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)/'window.png'
            def helper(args, **_):
                Path(args[args.index('--png') + 1]).write_bytes(b'new frame')
                return SimpleNamespace(returncode=0, stdout='{"width": 1, "backend": "printwindow"}', stderr='')
            with patch('window_capture.validate_target'):
                with patch('window_capture.subprocess.run', side_effect=helper) as run:
                    result = capture_png(output, hwnd=1, process_id=2, helper=Path('unused.exe'))
            self.assertNotEqual(run.call_args.args[0][run.call_args.args[0].index('--png') + 1], str(output))
            self.assertEqual(output.read_bytes(), b'new frame')
            self.assertFalse(result['presentationVerified'])
            self.assertEqual(list(Path(directory).iterdir()), [output])

    def test_cli_probe_forms(self):
        self.assertIsNone(parse_probe())
        probe = parse_probe(['7', '10', '20', '192', '12'])
        self.assertEqual(probe_arguments(probe), ['--probe', '7', '10.0', '20.0', '192.0', '12.0'])
        with tempfile.TemporaryDirectory() as directory:
            hook = Path(directory)/'probe.json'
            hook.write_text(json.dumps({'token': 3, 'pixelRatio': 1.5,
                'rect': {'x': 2, 'y': 4, 'width': 128, 'height': 8}}), encoding='utf-8')
            self.assertEqual(probe_arguments(parse_probe(json_path=hook)),
                             ['--probe', '3', '3.0', '6.0', '192.0', '12.0'])
            hook.write_text('{"token": 3}', encoding='utf-8')
            with self.assertRaises(ValueError):
                parse_probe(json_path=hook)
        with self.assertRaises(ValueError):
            parse_probe(['1', '0', '0', '1', '1'], 'probe.json')

    def test_recording_without_completion_metadata_fails_clearly(self):
        recording = Recording(Path('unused.mp4'), hwnd=1, process_id=2, helper=Path('unused.exe'))
        recording.capture = MagicMock(**{'wait.return_value': 0, 'poll.return_value': 0})
        recording.capture.stderr.read.return_value = b''
        recording.encoder = MagicMock(**{'wait.return_value': 0, 'poll.return_value': 0})
        with self.assertRaisesRegex(RuntimeError, 'without completion metadata'):
            recording.finish()

    def test_plain_text_helper_error_is_preserved(self):
        with tempfile.TemporaryDirectory() as directory:
            with patch('window_capture.validate_target'):
                with patch('window_capture.subprocess.run') as run:
                    run.return_value.returncode = 1
                    run.return_value.stderr = 'WGC error: target unavailable'
                    with self.assertRaisesRegex(CaptureError, 'target unavailable') as raised:
                        capture_png(Path(directory)/'window.png', hwnd=1, process_id=2, helper=Path('unused.exe'))
                    self.assertEqual(raised.exception.diagnostics, {})

    def test_a_report_must_name_its_backend(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)/'window.png'
            def helper(args, **_):
                Path(args[args.index('--png') + 1]).write_bytes(b'frame')
                return SimpleNamespace(returncode=0, stdout='{"width": 1}', stderr='')
            with patch('window_capture.validate_target'):
                with patch('window_capture.subprocess.run', side_effect=helper):
                    with self.assertRaises(CaptureError):
                        capture_png(output, hwnd=1, process_id=2, helper=Path('unused.exe'))
            self.assertFalse(output.exists())

    def test_a_wgc_request_is_not_served_by_printwindow(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)/'window.png'
            def helper(args, **_):
                Path(args[args.index('--png') + 1]).write_bytes(b'frame')
                return SimpleNamespace(returncode=0, stdout='{"backend": "printwindow"}', stderr='')
            with patch('window_capture.validate_target'):
                with patch('window_capture.subprocess.run', side_effect=helper) as run:
                    with self.assertRaises(CaptureError):
                        capture_png(output, hwnd=1, process_id=2, helper=Path('unused.exe'), backend='wgc')
            run.assert_called_once()
            self.assertFalse(output.exists())


class EnsureHelperTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.sources = root/'tools/window_capture'
        self.sources.mkdir(parents=True)
        (self.sources/'capture.cpp').write_text('source')
        self.published = self.sources/'build/published/window_capture.exe'
        for name, value in (('HELPER_SOURCES', self.sources), ('PUBLISHED_HELPER', self.published),
                            ('HELPER_CANDIDATES', (self.published,))):
            patcher = patch.object(window_capture, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        environment = patch.dict('os.environ', clear=False)
        environment.start()
        self.addCleanup(environment.stop)
        window_capture.os.environ.pop('WINDOW_CAPTURE', None)
        window_capture.os.environ['CMAKE'] = 'cmake-test'

    def build(self, code=0):
        def run(command, **_):
            if '--build' in command:
                staged = self.sources/'build/staging/Release/window_capture.exe'
                staged.parent.mkdir(parents=True, exist_ok=True)
                staged.write_bytes(b'built' if code == 0 else b'half')
            return SimpleNamespace(returncode=code, stdout='out', stderr='compile error' if code else '')
        return patch('window_capture.subprocess.run', side_effect=run)

    def test_missing_explicit_helper_errors_and_never_builds(self):
        with self.build() as run:
            with self.assertRaisesRegex(CaptureError, 'missing'):
                ensure_helper(Path(self.temporary.name)/'none.exe')
            run.assert_not_called()

    def test_explicit_helper_is_used_as_given(self):
        explicit = Path(self.temporary.name)/'explicit.exe'
        explicit.write_bytes(b'old')
        with self.build() as run:
            self.assertEqual(ensure_helper(explicit), explicit)
            run.assert_not_called()

    def test_missing_helper_is_built_and_published(self):
        with self.build() as run:
            self.assertEqual(ensure_helper(), self.published)
        self.assertEqual(run.call_count, 2)
        self.assertEqual(self.published.read_bytes(), b'built')

    def test_stale_helper_is_built(self):
        self.published.parent.mkdir(parents=True)
        self.published.write_bytes(b'old')
        window_capture.os.utime(self.published, (1, 1))
        with self.build():
            self.assertEqual(ensure_helper(), self.published)
        self.assertEqual(self.published.read_bytes(), b'built')

    def test_failed_build_reports_its_log_and_publishes_nothing(self):
        with self.build(code=1):
            with self.assertRaises(CaptureError) as raised:
                ensure_helper()
        self.assertEqual(raised.exception.diagnostics['error'], 'native_tool_build_failed')
        self.assertIn('compile error', Path(raised.exception.diagnostics['log']).read_text(encoding='utf-8'))
        self.assertFalse(self.published.exists())


if __name__ == '__main__':
    unittest.main()
