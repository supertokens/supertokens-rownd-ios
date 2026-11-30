import { spawn } from 'node:child_process';

export class SimctlTimeoutError extends Error {}

// A wedged CoreSimulatorService leaves simctl blocked forever, and killing only xcrun
// leaves simctl running. Run it in its own process group and kill the whole group.
export function simctl(args: string[], timeoutMs: number, maxBuffer = 4 * 1024 * 1024) {
  const description = `xcrun simctl ${args.join(' ')}`;
  return new Promise<string>((resolve, reject) => {
    const child = spawn('xcrun', ['simctl', ...args], { detached: true, stdio: ['ignore', 'pipe', 'inherit'] });
    const chunks: Buffer[] = [];
    let size = 0;
    const fail = (error: Error) => {
      clearTimeout(timer);
      try {
        process.kill(-child.pid!, 'SIGKILL');
      } catch {
        // The group already exited.
      }
      reject(error);
    };
    const timer = setTimeout(() => fail(new SimctlTimeoutError(
      `${description} did not finish within ${timeoutMs / 1000}s; CoreSimulatorService may be wedged`)), timeoutMs);
    child.stdout.on('data', (chunk: Buffer) => {
      size += chunk.length;
      if (size > maxBuffer) fail(new Error(`${description} exceeded ${maxBuffer} bytes of output`));
      else chunks.push(chunk);
    });
    child.once('error', fail);
    child.once('close', (code, signal) => {
      clearTimeout(timer);
      if (code === 0) resolve(Buffer.concat(chunks).toString('utf8'));
      else reject(new Error(`${description} exited with code ${code}, signal ${signal}`));
    });
  });
}
