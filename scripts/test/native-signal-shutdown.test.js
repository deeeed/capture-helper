const { test } = require('node:test');
const assert = require('node:assert/strict');
const { existsSync, mkdtempSync, readFileSync, rmSync, statSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { spawn } = require('node:child_process');

const ROOT = join(__dirname, '..', '..');
const WRAPPER = join(ROOT, 'bin', 'capture-helper.js');

function resolveReleaseBinary() {
  if (process.env.CAPTURE_HELPER_TEST_NATIVE_BIN) {
    return process.env.CAPTURE_HELPER_TEST_NATIVE_BIN;
  }
  const candidates = [
    join(ROOT, 'native', 'capture-helper'),
    join(ROOT, '.build', 'apple', 'Products', 'Release', 'capture-helper'),
    join(ROOT, '.build', 'release', 'capture-helper'),
  ];
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate;
  }
  return null;
}

async function runSignalScenario({
  executable,
  args,
  signal,
  readyToken,
  direct = false,
  stallBeforeFirstFrame = false,
  outputPath = null,
}) {
  const dir = mkdtempSync(join(tmpdir(), 'capture-helper-sig-'));
  const socketPath = `/tmp/ch-js-${process.pid}-${Math.random().toString(16).slice(2, 10)}.sock`;
  const lockPath = join(dir, 'access.lock');
  const resolvedOutput = outputPath ? join(dir, outputPath) : null;
  const finalArgs = args.map((arg) => (arg === '__OUT__' ? resolvedOutput : arg));

  const env = {
    ...process.env,
    CAPTURE_HELPER_TEST_SOCKET_PATH: socketPath,
    CAPTURE_HELPER_TEST_ACCESS_PATH: lockPath,
    CAPTURE_HELPER_IDLE_TIMEOUT: '0.3',
    CAPTURE_HELPER_ALLOW_HEADLESS_BROKER: '1',
    CAPTURE_HELPER_SKIP_UPDATE_CHECK: '1',
    CAPTURE_HELPER_TEST_INTERRUPT_AFTER_FRAMES: stallBeforeFirstFrame ? '0' : '10000',
  };
  if (direct) {
    env.CAPTURE_HELPER_NO_BROKER = '1';
  } else {
    delete env.CAPTURE_HELPER_NO_BROKER;
  }
  if (stallBeforeFirstFrame) {
    env.CAPTURE_HELPER_TEST_STALL_BEFORE_FIRST_FRAME = '1';
  }

  let child;
  try {
    child = spawn(executable, finalArgs, { env, stdio: ['pipe', 'pipe', 'pipe'] });
    let stderr = '';
    let ready = false;
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
      if (stderr.includes(readyToken)) {
        ready = true;
      }
    });
    child.stdout.resume();

    const readyDeadline = Date.now() + 5000;
    while (!ready && child.exitCode === null && child.signalCode === null && Date.now() < readyDeadline) {
      await new Promise((resolve) => setTimeout(resolve, 15));
    }
    assert.equal(ready, true, `Process did not emit ${readyToken} within 5s. stderr=${stderr}`);

    const started = Date.now();
    child.kill(signal);
    const exit = await waitForClose(child, 3000);
    const elapsedMs = Date.now() - started;

    const outputExists = resolvedOutput ? existsSync(resolvedOutput) : false;
    const outputSize = outputExists ? statSync(resolvedOutput).size : 0;
    const timingPath = resolvedOutput ? `${resolvedOutput}.timing.json` : null;
    const timingExists = timingPath ? existsSync(timingPath) : false;
    const timing = timingExists ? JSON.parse(readFileSync(timingPath, 'utf8')) : null;

    if (!direct) {
      // Wait briefly for the auto-spawned test broker to exit on idle so /tmp stays clean.
      const idleDeadline = Date.now() + 3000;
      while (existsSync(socketPath) && Date.now() < idleDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 25));
      }
    }

    return {
      exit,
      elapsedMs,
      stderr,
      outputExists,
      outputSize,
      timingExists,
      timing,
    };
  } finally {
    if (child && child.exitCode === null && child.signalCode === null) {
      try {
        child.kill('SIGKILL');
      } catch {}
    }
    rmSync(dir, { recursive: true, force: true });
    rmSync(socketPath, { force: true });
  }
}

function waitForClose(child, timeoutMs) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      try {
        child.kill('SIGKILL');
      } catch {}
      reject(new Error(`Process did not exit within ${timeoutMs}ms after signal`));
    }, timeoutMs);
    child.once('error', (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once('close', (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal });
    });
  });
}

test('release native binary exits cleanly on SIGINT/SIGTERM in framed and direct modes', async (t) => {
  if (process.platform !== 'darwin') {
    t.skip('native macOS Swift release binary test only applies on darwin');
    return;
  }

  const nativeBin = resolveReleaseBinary();
  if (!nativeBin) {
    if (process.env.CI) {
      assert.fail('Expected built native/capture-helper release binary in CI before running test:js');
    }
    t.skip('Release binary not built yet (run `npm run build:native` first)');
    return;
  }

  const recordCases = [
    { name: 'broker record --framed SIGINT', args: ['record', '--framed', '--window-id', '1', '--output', '__OUT__'], signal: 'SIGINT', direct: false },
    { name: 'broker record --framed SIGTERM', args: ['record', '--framed', '--window-id', '1', '--output', '__OUT__'], signal: 'SIGTERM', direct: false },
    { name: 'broker record (non-framed) SIGINT', args: ['record', '--window-id', '1', '--output', '__OUT__'], signal: 'SIGINT', direct: false },
    { name: 'direct record --framed SIGINT', args: ['record', '--framed', '--window-id', '1', '--output', '__OUT__'], signal: 'SIGINT', direct: true },
    { name: 'direct record --framed SIGTERM', args: ['record', '--framed', '--window-id', '1', '--output', '__OUT__'], signal: 'SIGTERM', direct: true },
  ];

  for (const tc of recordCases) {
    const res = await runSignalScenario({
      executable: nativeBin,
      args: tc.args,
      signal: tc.signal,
      readyToken: '"record_ready"',
      direct: tc.direct,
      outputPath: 'out.mp4',
    });
    assert.deepEqual(res.exit, { code: 0, signal: null }, `${tc.name}: ${res.stderr}`);
    assert.ok(res.elapsedMs < 2500, `${tc.name} took ${res.elapsedMs}ms`);
    assert.ok(res.stderr.includes('"record_complete"'), `${tc.name}: ${res.stderr}`);
    assert.ok(res.outputExists && res.outputSize > 0, `${tc.name} produced empty output`);
    assert.ok(res.timingExists && Array.isArray(res.timing.frames_ms) && res.timing.frames_ms.length > 0, `${tc.name} missing timing sidecar`);
  }

  // Framed stream (with open stdin) must also exit cleanly on SIGINT in broker and direct modes.
  for (const direct of [false, true]) {
    const res = await runSignalScenario({
      executable: nativeBin,
      args: ['stream', '--framed', '--window-id', '1'],
      signal: 'SIGINT',
      readyToken: '"added"',
      direct,
    });
    assert.deepEqual(res.exit, { code: 0, signal: null }, `stream direct=${direct}: ${res.stderr}`);
    assert.ok(res.elapsedMs < 2500, `stream direct=${direct} took ${res.elapsedMs}ms`);
  }

  // 0-frame stalled framed recording must exit promptly on SIGINT without waiting for the 3s first-frame timer.
  const stalled = await runSignalScenario({
    executable: nativeBin,
    args: ['record', '--framed', '--window-id', '1', '--output', '__OUT__'],
    signal: 'SIGINT',
    readyToken: '"record_waiting"',
    direct: false,
    stallBeforeFirstFrame: true,
    outputPath: 'zero.mp4',
  });
  assert.deepEqual(stalled.exit, { code: 1, signal: null }, stalled.stderr);
  assert.ok(stalled.elapsedMs < 2000, `stalled SIGINT took ${stalled.elapsedMs}ms`);
  assert.equal(stalled.outputExists, false);

  // Wrapper invocation (bin/capture-helper.js) must forward SIGINT and preserve exit 0.
  if (existsSync(join(ROOT, 'native', 'capture-helper'))) {
    const wrapped = await runSignalScenario({
      executable: process.execPath,
      args: [WRAPPER, 'record', '--framed', '--window-id', '1', '--output', '__OUT__', '--no-update-check'],
      signal: 'SIGINT',
      readyToken: '"record_ready"',
      direct: false,
      outputPath: 'wrapped.mp4',
    });
    assert.deepEqual(wrapped.exit, { code: 0, signal: null }, wrapped.stderr);
    assert.ok(wrapped.elapsedMs < 2500, `wrapped SIGINT took ${wrapped.elapsedMs}ms`);
    assert.ok(wrapped.outputExists && wrapped.outputSize > 0);
  }
});
