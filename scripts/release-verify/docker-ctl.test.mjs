// Regression tests for docker/bin/openbox-ctl and openbox-panel-ctl concurrency & pid handling.
// Requires Linux /proc (run inside CI or a Linux host): node --test scripts/release-verify/docker-ctl.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');

function setupCtl(t) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'ob-dctl-'));
  const root = path.join(base, 'root');
  const state = path.join(base, 'state');
  fs.mkdirSync(path.join(root, 'openwrt', 'bin'), { recursive: true });
  fs.mkdirSync(path.join(root, 'debian', 'bin'), { recursive: true });
  fs.mkdirSync(state, { recursive: true });

  const kernel = [
    '#!/bin/sh',
    'openbox_kernel_ready() { sleep 0.3; return 0; }',
    'case "$0" in */openbox-kernel) ;; *) return 0 ;; esac',
    'echo "kernel-start $$" >> "$FAKE_STATE/kernel-starts.log"',
    'exec sleep 60',
    '',
  ].join('\n');
  fs.writeFileSync(path.join(root, 'openwrt', 'bin', 'openbox-kernel'), kernel, { mode: 0o755 });
  fs.chmodSync(path.join(root, 'openwrt', 'bin', 'openbox-kernel'), 0o755);

  const debCtl = [
    '#!/bin/sh',
    'echo "$1" >> "$FAKE_STATE/deb-ctl.log"',
    'exit 0',
    '',
  ].join('\n');
  fs.writeFileSync(path.join(root, 'debian', 'bin', 'openbox-ctl'), debCtl, { mode: 0o755 });
  fs.chmodSync(path.join(root, 'debian', 'bin', 'openbox-ctl'), 0o755);

  const src = fs.readFileSync(path.join(repoRoot, 'docker', 'bin', 'openbox-ctl'), 'utf8')
    .replace(/\r\n/g, '\n')
    .replace('ROOT=/opt/open-box', `ROOT="${root}"`);
  const ctl = path.join(base, 'openbox-ctl');
  fs.writeFileSync(ctl, src, { mode: 0o755 });
  fs.chmodSync(ctl, 0o755);

  const panelCtl = path.join(base, 'openbox-panel-ctl');
  fs.writeFileSync(panelCtl, fs.readFileSync(path.join(repoRoot, 'docker', 'bin', 'openbox-panel-ctl'), 'utf8').replace(/\r\n/g, '\n'), { mode: 0o755 });
  fs.chmodSync(panelCtl, 0o755);

  const env = {
    ...process.env,
    FAKE_STATE: state,
    OPENBOX_CORE_PID_FILE: path.join(base, 'core.pid'),
    OPENBOX_SUPERVISOR_PID_FILE: path.join(base, 'sup.pid'),
    OPENBOX_CTL_LOCK_DIR: path.join(base, 'ctl.lock'),
    OPENBOX_CORE_LOG: path.join(base, 'core.log'),
    OPENBOX_PANEL_PID_FILE: path.join(base, 'panel.pid'),
  };

  const cleanup = () => {
    spawnSync('sh', ['-c', 'pkill -9 -f "ob-dctl-[A-Za-z0-9]*/root/openwrt" || true'], { stdio: 'ignore' });
    try { fs.rmSync(base, { recursive: true, force: true }); } catch {}
  };
  t.after(cleanup);

  const run = (script, args) => new Promise((resolve) => {
    const child = spawn(script, args, { env });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d.toString(); });
    child.stderr.on('data', (d) => { stderr += d.toString(); });
    child.on('error', (err) => resolve({ code: -1, stdout, stderr: stderr + String(err) }));
    child.on('close', (code) => resolve({ code, stdout, stderr }));
  });

  return { base, root, state, ctl, panelCtl, env, run };
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('concurrent openbox-ctl start spawns one supervisor and stop leaves no orphans', { skip: process.platform !== 'linux' }, async (t) => {
  const s = setupCtl(t);
  const results = await Promise.all(Array.from({ length: 8 }, () => s.run(s.ctl, ['start'])));
  for (const r of results) {
    assert.equal(r.code, 0, `start failed: ${r.stderr}`);
  }
  await sleep(1500);
  const preStarts = fs.readFileSync(path.join(s.state, 'deb-ctl.log'), 'utf8').trim().split('\n').filter((l) => l === 'pre-start');
  assert.equal(preStarts.length, 1, `expected exactly 1 pre-start, got ${preStarts.length}`);
  const kernelStarts = fs.readFileSync(path.join(s.state, 'kernel-starts.log'), 'utf8').trim().split('\n');
  assert.equal(kernelStarts.length, 1, `expected 1 kernel start, got ${kernelStarts.length}`);

  const st = await s.run(s.ctl, ['status']);
  assert.equal(st.code, 0);
  assert.match(st.stdout, /running/);

  const stopR = await s.run(s.ctl, ['stop']);
  assert.equal(stopR.code, 0, `stop failed: ${stopR.stderr}`);
  const beforeLog = fs.readFileSync(path.join(s.state, 'deb-ctl.log'), 'utf8');
  await sleep(3000);
  const afterLog = fs.readFileSync(path.join(s.state, 'deb-ctl.log'), 'utf8');
  assert.equal(afterLog, beforeLog, 'orphan supervisor kept running pre-start after stop');

  const st2 = await s.run(s.ctl, ['status']);
  assert.equal(st2.code, 3);
  assert.match(st2.stdout, /inactive/);
});

test('openbox-ctl never signals recycled/unrelated or invalid pids from pid files', { skip: process.platform !== 'linux' }, async (t) => {
  const s = setupCtl(t);
  const victim = spawn('sleep', ['60'], { stdio: 'ignore' });
  t.after(() => { try { victim.kill('SIGKILL'); } catch {} });
  assert.ok(victim.pid > 1);

  fs.writeFileSync(s.env.OPENBOX_SUPERVISOR_PID_FILE, `${victim.pid}\n`);
  const stopR = await s.run(s.ctl, ['stop']);
  assert.equal(stopR.code, 0, stopR.stderr);
  assert.doesNotThrow(() => process.kill(victim.pid, 0), 'unrelated process was killed by stop');

  fs.writeFileSync(s.env.OPENBOX_CORE_PID_FILE, '0\n');
  const st0 = await s.run(s.ctl, ['status']);
  assert.equal(st0.code, 3);
  assert.match(st0.stdout, /inactive/);

  fs.writeFileSync(s.env.OPENBOX_SUPERVISOR_PID_FILE, 'abc\n');
  const stBad = await s.run(s.ctl, ['stop']);
  assert.equal(stBad.code, 0);
});

test('openbox-panel-ctl only signals real openbox-panel processes', { skip: process.platform !== 'linux' }, async (t) => {
  const s = setupCtl(t);
  const victim = spawn('sleep', ['60'], { stdio: 'ignore' });
  t.after(() => { try { victim.kill('SIGKILL'); } catch {} });

  fs.writeFileSync(s.env.OPENBOX_PANEL_PID_FILE, `${victim.pid}\n`);
  const st = await s.run(s.panelCtl, ['status']);
  assert.equal(st.code, 3);
  const rs = await s.run(s.panelCtl, ['restart']);
  assert.notEqual(rs.code, 0);
  assert.doesNotThrow(() => process.kill(victim.pid, 0), 'unrelated process was killed by openbox-panel-ctl restart');

  // Real process whose argv[0] contains "openbox-panel"
  const fakeBin = path.join(s.base, 'openbox-panel');
  fs.copyFileSync('/bin/sleep', fakeBin);
  fs.chmodSync(fakeBin, 0o755);
  const child = spawn(fakeBin, ['60'], { stdio: 'ignore' });
  t.after(() => { try { child.kill('SIGKILL'); } catch {} });
  const exited = new Promise((r) => child.on('exit', (code, signal) => r({ code, signal })));
  fs.writeFileSync(s.env.OPENBOX_PANEL_PID_FILE, `${child.pid}\n`);
  await sleep(100);

  const stOk = await s.run(s.panelCtl, ['status']);
  assert.equal(stOk.code, 0, stOk.stderr);
  assert.match(stOk.stdout, /running/);

  const rsOk = await s.run(s.panelCtl, ['restart']);
  assert.equal(rsOk.code, 0, rsOk.stderr);
  await exited;
});
