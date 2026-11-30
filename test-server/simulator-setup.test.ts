import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { appendFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { parseEnvironmentExports, prepareSimulator } from './simulator-setup';

test('simulator setup exports are returned and forwarded to later workflow steps', async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), 'ios simulator setup '));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const githubEnv = path.join(directory, 'github-env');
  writeFileSync(githubEnv, 'EXISTING=1\n');
  let scriptEnv = '';
  const exported = await prepareSimulator(async (file) => {
    scriptEnv = file;
    await appendFile(file, 'IOS_SIMULATOR_UDID=ABC\nIOS_SIMULATOR_DESTINATION=platform=iOS Simulator,id=ABC\n');
  }, githubEnv);
  assert.notEqual(scriptEnv, githubEnv);
  assert.deepEqual(exported, {
    IOS_SIMULATOR_UDID: 'ABC',
    IOS_SIMULATOR_DESTINATION: 'platform=iOS Simulator,id=ABC',
  });
  assert.equal(readFileSync(githubEnv, 'utf8'),
    'EXISTING=1\nIOS_SIMULATOR_UDID=ABC\nIOS_SIMULATOR_DESTINATION=platform=iOS Simulator,id=ABC\n');
});

test('simulator setup failures propagate without forwarding exports', async (t) => {
  const directory = mkdtempSync(path.join(tmpdir(), 'ios simulator setup failure '));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const githubEnv = path.join(directory, 'github-env');
  writeFileSync(githubEnv, '');
  await assert.rejects(prepareSimulator(async (file) => {
    await appendFile(file, 'IOS_SIMULATOR_UDID=ABC\n');
    throw new Error('boot failed');
  }, githubEnv), /boot failed/);
  assert.equal(readFileSync(githubEnv, 'utf8'), '');
});

test('multiline GITHUB_ENV syntax is rejected instead of misparsed', () => {
  assert.throws(() => parseEnvironmentExports('VALUE<<EOF\nx\nEOF\n'), /Unsupported simulator setup export/);
});
