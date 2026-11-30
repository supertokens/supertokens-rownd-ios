#!/usr/bin/env python3
"""Bound simulator boot and reap the entire command group on timeout.

Usage:
  boot-ios-simulator.py UDID FALLBACK_RUNTIME DEVICE_TYPE
  boot-ios-simulator.py bounded SECONDS COMMAND...
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import uuid

SIMULATOR_SERVICE = 'com.apple.CoreSimulator.CoreSimulatorService'


def run(command, timeout, stdout=None):
    process = subprocess.Popen(command, start_new_session=True, stdout=stdout)
    try:
        return process.wait(timeout=timeout) == 0
    except subprocess.TimeoutExpired:
        # stderr: callers capture stdout as command output.
        print(f"::warning::Timed out after {timeout}s: {' '.join(command)}", file=sys.stderr, flush=True)
        return False
    finally:
        # simctl can leave children behind; don't wait on an unbounded cleanup command.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait(timeout=5)


def capture(command, timeout):
    with tempfile.TemporaryFile(mode='w+') as output:
        if not run(command, timeout, stdout=output):
            return None
        output.seek(0)
        return output.read()


def create_device(runtime, device_type, capturer=capture):
    # The first call after a service restart relaunches CoreSimulatorService and rediscovers runtimes.
    output = capturer(['xcrun', 'simctl', 'create', 'Rownd CI fallback', device_type, runtime], 120)
    if output is None:
        return None
    try:
        return str(uuid.UUID(output.strip())).upper()
    except ValueError:
        print('::error::Simulator creation returned an invalid UDID', flush=True)
        return None


def is_responsive(udid, capturer=capture):
    # bootstatus has reported "Finished" while CoreSimulatorService stopped answering later
    # simctl calls, so require a working device listing before handing off. Healthy CI boots
    # still keep the service busy for 60-90s after "Finished".
    for _ in range(2):
        output = capturer(['xcrun', 'simctl', 'list', 'devices', '--json'], 90)
        if output is None:
            continue
        try:
            devices = [device for runtime in json.loads(output)['devices'].values() for device in runtime]
        except (ValueError, KeyError, AttributeError, TypeError):
            print('::warning::simctl returned an unreadable device list', flush=True)
            continue
        return any(device.get('udid') == udid and device.get('state') == 'Booted' for device in devices)
    return False


def reset_simulator(udid, runner=run):
    if not runner(['xcrun', 'simctl', 'shutdown', udid], 30):
        print('::warning::Simulator shutdown failed; killing its processes', flush=True)
    # Kill the stalled device's launchd_sim tree so the fallback doesn't boot alongside it,
    # then restart the service in case it is wedged. launchd relaunches it on the next simctl call.
    runner(['pkill', '-9', '-f', f'CoreSimulator/Devices/{udid}/'], 10)
    runner(['killall', '-9', SIMULATOR_SERVICE], 10)


def boot(udid, fallback_runtime, device_type, runner=run, creator=create_device,
         responsive=is_responsive, reset=reset_simulator):
    # A healthy cold boot on CI has taken over four minutes. Leave it five before retrying.
    for attempt, timeout in enumerate((300, 180)):
        if runner(['xcrun', 'simctl', 'bootstatus', udid, '-b'], timeout):
            if responsive(udid):
                return udid
            print(f'::warning::Simulator attempt {attempt + 1} finished booting, but simctl did not '
                  'list it as booted (hung or reported another state)', flush=True)
        else:
            print(f'::warning::Simulator boot attempt {attempt + 1} failed', flush=True)
        runner(['xcrun', 'simctl', 'list', 'devices'], 10)
        runner(['xcrun', 'simctl', 'spawn', udid, 'log', 'show', '--last', '2m',
                '--style', 'compact', '--predicate',
                'process == "backboardd" OR process == "SpringBoard"'], 15)
        if attempt == 0:
            reset(udid, runner)
            print(f'Creating fresh fallback device on {fallback_runtime}; '
                  'the original device did not become ready', flush=True)
            udid = creator(fallback_runtime, device_type)
            if not udid:
                print('::error::Could not create fallback simulator', flush=True)
                return None
            print(f'Fallback simulator: {udid} ({fallback_runtime})', flush=True)
    print('::error::Simulator failed both bounded boot attempts', flush=True)
    return None


if __name__ == '__main__':
    def terminate(signum, _frame):
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    if sys.argv[1] == 'bounded':
        sys.exit(0 if run(sys.argv[3:], int(sys.argv[2])) else 1)
    ready_udid = boot(*sys.argv[1:])
    if not ready_udid:
        sys.exit(1)
    with open(os.environ['GITHUB_ENV'], 'a') as environment:
        environment.write(f'IOS_SIMULATOR_UDID={ready_udid}\n'
                          f'IOS_SIMULATOR_DESTINATION=platform=iOS Simulator,id={ready_udid}\n')
