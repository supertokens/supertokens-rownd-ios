import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('boot', Path(__file__).with_name('boot-ios-simulator.py'))
boot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(boot)

# Worst case for the boot helper alone; setup-ios-simulator.sh adds ~250s within a 25-minute step.
BOOT_BUDGET = 1100


def label(command):
    return command[2] if command[0] == 'xcrun' else command[0]


class BootTests(unittest.TestCase):
    def simulate(self, boot_results, responsive_results=None, shutdown=True, created_udid='fresh-udid'):
        calls = []
        responsive_results = list(responsive_results or [True] * len(boot_results))

        def runner(command, timeout):
            calls.append((command, timeout))
            if command[2] == 'bootstatus':
                return boot_results.pop(0)
            if command[2] == 'shutdown':
                return shutdown
            return True

        def creator(runtime, device_type):
            self.assertEqual(runtime, 'ios-26-2')
            self.assertEqual(device_type, 'iphone-17')
            calls.append((['xcrun', 'simctl', 'create'], 120))
            return created_udid

        def responsive(udid):
            # Two bounded device listings.
            calls.append((['xcrun', 'simctl', 'list-responsive', udid], 180))
            return responsive_results.pop(0)

        result = boot.boot('test-udid', 'ios-26-2', 'iphone-17', runner, creator, responsive)
        return result, calls

    def test_success_does_not_reboot(self):
        result, calls = self.simulate([True])
        self.assertEqual(result, 'test-udid')
        self.assertEqual([label(command) for command, _ in calls], ['bootstatus', 'list-responsive'])

    def test_failure_resets_service_and_retries_fresh_device(self):
        result, calls = self.simulate([False, True])
        self.assertEqual(result, 'fresh-udid')
        self.assertEqual([label(command) for command, _ in calls],
                         ['bootstatus', 'list', 'spawn', 'shutdown', 'pkill', 'killall', 'create',
                          'bootstatus', 'list-responsive'])
        self.assertEqual(calls[0][0][3], 'test-udid')
        self.assertIn(['pkill', '-9', '-f', 'CoreSimulator/Devices/test-udid/'], [command for command, _ in calls])
        self.assertIn(['killall', '-9', 'com.apple.CoreSimulator.CoreSimulatorService'],
                      [command for command, _ in calls])
        self.assertEqual(calls[-2][0][3], 'fresh-udid')

    def test_unresponsive_service_after_boot_uses_fallback(self):
        result, calls = self.simulate([True, True], responsive_results=[False, True])
        self.assertEqual(result, 'fresh-udid')
        self.assertIn('killall', [label(command) for command, _ in calls])
        self.assertEqual(sum(label(command) == 'bootstatus' for command, _ in calls), 2)

    def test_second_failure_is_terminal_and_bounded(self):
        result, calls = self.simulate([True, True], responsive_results=[False, False])
        self.assertFalse(result)
        self.assertEqual(sum(label(command) == 'bootstatus' for command, _ in calls), 2)
        self.assertLessEqual(sum(timeout for _, timeout in calls), BOOT_BUDGET)
        self.assertFalse(any('delete' in command or 'erase' in command for command, _ in calls))

    def test_failed_shutdown_still_stops_device_before_fallback(self):
        result, calls = self.simulate([False, True], shutdown=False)
        self.assertEqual(result, 'fresh-udid')
        labels = [label(command) for command, _ in calls]
        self.assertLess(labels.index('pkill'), labels.index('create'))

    def test_failed_creation_does_not_retry_original_device(self):
        result, calls = self.simulate([False], created_udid=None)
        self.assertIsNone(result)
        self.assertEqual(sum(label(command) == 'bootstatus' for command, _ in calls), 1)

    def test_responsiveness_requires_listing_with_booted_device(self):
        def listing(state):
            return json.dumps({'devices': {'ios-26-0': [{'udid': 'test-udid', 'state': state}]}})

        for outputs, expected in [
            ([listing('Booted')], True),
            ([None, listing('Booted')], True),
            ([None, None], False),
            ([listing('Shutdown')], False),
            (['not json', listing('Booted')], True),
        ]:
            with self.subTest(outputs=outputs):
                calls = []

                def capturer(command, timeout):
                    calls.append((command, timeout))
                    return outputs[len(calls) - 1]

                self.assertIs(boot.is_responsive('test-udid', capturer), expected)
                self.assertLessEqual(sum(timeout for _, timeout in calls), 180)

    def test_timeout_kills_command_and_child(self):
        with tempfile.TemporaryDirectory() as directory:
            pid_file = Path(directory) / 'pids'
            script = (
                'import os, subprocess, sys, time; '
                'child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"]); '
                f'open({str(pid_file)!r}, "w").write(f"{{os.getpid()}} {{child.pid}}"); '
                'time.sleep(60)'
            )
            self.assertFalse(boot.run([sys.executable, '-c', script], 1))
            for pid in pid_file.read_text().split():
                # An orphan may briefly be a zombie; it must not still be running.
                status = subprocess.run(['ps', '-o', 'stat=', '-p', pid], capture_output=True, text=True)
                self.assertTrue(status.returncode != 0 or status.stdout.strip().startswith('Z'))

    def test_bounded_cli_passes_output_and_fails_on_hang(self):
        script = str(Path(__file__).with_name('boot-ios-simulator.py'))
        ok = subprocess.run([sys.executable, script, 'bounded', '5', 'echo', 'listing'],
                            capture_output=True, text=True, timeout=10)
        self.assertEqual((ok.returncode, ok.stdout), (0, 'listing\n'))
        hung = subprocess.run([sys.executable, script, 'bounded', '1', 'sleep', '30'],
                              capture_output=True, text=True, timeout=10)
        self.assertEqual(hung.returncode, 1)
        self.assertEqual(hung.stdout, '')
        self.assertIn('Timed out after 1s: sleep 30', hung.stderr)


if __name__ == '__main__':
    unittest.main()
