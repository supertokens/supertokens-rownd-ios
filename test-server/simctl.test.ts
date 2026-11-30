import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { simctl, SimctlTimeoutError } from './simctl';
import { resolveSimulatorDestinations } from './simulator-destination';

function fakeXcrun(t: { after: (fn: () => void) => void }, body: string) {
  const directory = mkdtempSync(path.join(tmpdir(), 'ios simctl '));
  const previousPath = process.env.PATH;
  t.after(() => {
    process.env.PATH = previousPath;
    rmSync(directory, { recursive: true, force: true });
  });
  writeFileSync(path.join(directory, 'xcrun'), `#!${process.execPath}\n${body}`, { mode: 0o755 });
  process.env.PATH = `${directory}:${previousPath}`;
  return directory;
}

function isRunning(pid: number) {
  // An orphan may briefly be a zombie; it must not still be running.
  const status = spawnSync('ps', ['-o', 'stat=', '-p', String(pid)], { encoding: 'utf8' });
  return status.status === 0 && !status.stdout.trim().startsWith('Z');
}

test('simctl returns output from a responsive CoreSimulator', async (t) => {
  fakeXcrun(t, `process.stdout.write(JSON.stringify(process.argv.slice(2)));`);
  assert.equal(await simctl(['list', '--json'], 5_000), '["simctl","list","--json"]');
});

test('simctl failures report the command and exit status', async (t) => {
  fakeXcrun(t, 'process.exit(3);');
  await assert.rejects(simctl(['list', '--json'], 5_000), /xcrun simctl list --json exited with code 3/);
});

test('a hung simctl is killed with its children and reported as a timeout', async (t) => {
  const directory = fakeXcrun(t, `
const { spawn } = require('node:child_process');
const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });
require('node:fs').writeFileSync(process.env.SIMCTL_PIDS, process.pid + ' ' + child.pid);
setInterval(() => {}, 1000);
`);
  const pids = path.join(directory, 'pids');
  process.env.SIMCTL_PIDS = pids;
  t.after(() => delete process.env.SIMCTL_PIDS);
  await assert.rejects(simctl(['list', '--json'], 1_000), (error: unknown) => {
    assert.ok(error instanceof SimctlTimeoutError);
    assert.match(error.message, /xcrun simctl list --json did not finish within 1s; CoreSimulatorService may be wedged/);
    return true;
  });
  await new Promise((resolve) => setTimeout(resolve, 200));
  for (const pid of readFileSync(pids, 'utf8').split(' ').map(Number)) assert.equal(isRunning(pid), false);
});

test('destination resolution fails clearly instead of hanging on a wedged service', async (t) => {
  fakeXcrun(t, 'setInterval(() => {}, 1000);');
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const resolving = resolveSimulatorDestinations(['platform=iOS Simulator,name=iPhone 17']);
  t.mock.timers.tick(120_000);
  await assert.rejects(resolving, /simctl list --json did not finish within 120s/);
});
