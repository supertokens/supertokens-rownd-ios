import { appendFile, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';

export function parseEnvironmentExports(content: string): Record<string, string> {
  const exported: Record<string, string> = {};
  for (const line of content.split('\n')) {
    if (!line) continue;
    const match = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/.exec(line);
    if (!match) throw new Error(`Unsupported simulator setup export: ${line}`);
    exported[match[1]] = match[2];
  }
  return exported;
}

// The provisioning script exports the booted device through GITHUB_ENV, which is only
// read by later workflow steps. Capture it so this process can target the same device.
export async function prepareSimulator(
  runScript: (githubEnv: string) => Promise<void>,
  githubEnv = process.env.GITHUB_ENV,
): Promise<Record<string, string>> {
  const directory = await mkdtemp(path.join(tmpdir(), 'ios-simulator-setup-'));
  try {
    const exportsFile = path.join(directory, 'env');
    await runScript(exportsFile);
    const content = await readFile(exportsFile, 'utf8');
    const exported = parseEnvironmentExports(content);
    if (githubEnv) await appendFile(githubEnv, content);
    return exported;
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}
