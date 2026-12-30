// Regression tests for `update.sh --probe` argument/env handling.
// Run: node --test scripts/release-verify/update-probe.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const updateSource = path.join(repoRoot, 'scripts', 'update.sh');

function findBash() {
  if (process.platform !== 'win32') return null;
  for (const candidate of [
    process.env.GIT_BASH,
    'C:\\Program Files\\Git\\bin\\bash.exe',
    'C:\\Program Files (x86)\\Git\\bin\\bash.exe',
  ].filter(Boolean)) {
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'bash';
}

const bash = findBash();
const toShPath = (p) => {
  const norm = p.replace(/\\/g, '/');
  if (process.platform !== 'win32') return norm;
  return norm.replace(/^([A-Za-z]):/, (_, d) => '/' + d.toLowerCase());
};

function makeSandbox(t, { healthy = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ob-update-probe-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const binDir = path.join(dir, 'bin');
  const tmpDir = path.join(dir, 'tmp');
  fs.mkdirSync(binDir);
  fs.mkdirSync(tmpDir);
  const sha = 'a'.repeat(64);
  const curl = [
    '#!/bin/sh',
    'echo "$@" >> "$PROBE_CURL_LOG"',
    'if [ "${PROBE_FAKE_FAIL:-0}" = "1" ]; then exit 28; fi',
    'if [ "$1" = "-sI" ]; then',
    '  for last; do :; done',
    '  case "$last" in',
    "    */releases/latest) printf 'Location: https://github.com/liandu2024/Open-Box/releases/tag/v0.1.529\\r\\n\\n' ;;",
    '    *) exit 28 ;;',
    '  esac',
    '  exit 0',
    'fi',
    'out=""',
    'url=""',
    'prev=""',
    'for a in "$@"; do',
    '  if [ "$prev" = "-o" ]; then out="$a"; fi',
    '  prev="$a"',
    '  url="$a"',
    'done',
    'case "$url" in',
    '  *.sha256)',
    '    name=${url##*/}',
    '    case "$name" in open-box-linux-*.sha256) file=open-box-linux-x64.tar.gz ;; *) file=update.sh ;; esac',
    `    if [ -n "$out" ]; then printf '${sha}  %s\\n' "$file" > "$out"; else printf '${sha}  %s\\n' "$file"; fi`,
    '    ;;',
    '  *) exit 28 ;;',
    'esac',
    'exit 0',
    '',
  ].join('\n');
  const curlPath = path.join(binDir, 'curl');
  fs.writeFileSync(curlPath, curl, { mode: 0o755 });
  fs.chmodSync(curlPath, 0o755);

  const script = path.join(dir, 'update.sh');
  const src = fs.readFileSync(updateSource, 'utf8').replace(/\r\n/g, '\n');
  fs.writeFileSync(script, src, { mode: 0o755 });
  fs.chmodSync(script, 0o755);
  return { dir, binDir, tmpDir, script, curlLog: path.join(dir, 'curl.log') };
}

function runUpdate(env, args) {
  const posix = toShPath;
  const scriptArg = posix(env.script);
  const argsStr = args.map((a) => `'${a.replace(/'/g, "'\\''")}'`).join(' ');
  // Use an explicit clean environment (no CHANNEL / MIRROR_PREFIX inherited),
  // which is how rpcd / LuCI spawn update.sh.
  const cleanEnv = { PATH: `${env.binDir}:/usr/bin:/bin`, TMPDIR: env.tmpDir, PROBE_CURL_LOG: env.curlLog, PROBE_FAKE_FAIL: env.fakeFail ? '1' : '0' };
  if (process.platform === 'win32') {
    cleanEnv.SystemRoot = process.env.SystemRoot || 'C:\\Windows';
  }
  const shellCmd = `PROBE_FAKE_FAIL='${env.fakeFail ? 1 : 0}' TMPDIR='${posix(env.tmpDir)}' PROBE_CURL_LOG='${posix(env.curlLog)}' PATH='${posix(env.binDir)}:/usr/bin:/bin' exec sh '${scriptArg}' ${argsStr}`;
  const result = spawnSync(bash || 'sh', ['-c', shellCmd], {
    env: cleanEnv,
    encoding: 'utf8',
  });
  return result;
}

test('--probe direct succeeds with clean environment and prints ok, exit 0', (t) => {
  const env = makeSandbox(t, { healthy: true });
  const r = runUpdate(env, ['--probe', 'direct']);
  assert.equal(r.status, 0, `stderr=${r.stderr}`);
  assert.equal(r.stderr, '');
  assert.match(r.stdout.trim(), /^ok \d+$/);
});

test('--probe <mirror> uses the mirror and still prints ok, exit 0', (t) => {
  const env = makeSandbox(t, { healthy: true });
  const mirror = 'https://mirror.example.test';
  const r = runUpdate(env, ['--probe', mirror]);
  assert.equal(r.status, 0, `stderr=${r.stderr}`);
  assert.equal(r.stderr, '');
  assert.match(r.stdout.trim(), /^ok \d+$/);
  const log = fs.readFileSync(env.curlLog, 'utf8');
  assert.ok(log.includes(mirror), `expected mirror URL in curl calls, got:\n${log}`);
});

test('--probe failures print a fail line on stdout, keep exit 0 and stderr clean', (t) => {
  const env = makeSandbox(t, { healthy: true });
  env.fakeFail = true;
  const r = runUpdate(env, ['--probe', 'direct']);
  assert.equal(r.status, 0, `stderr=${r.stderr}`);
  assert.equal(r.stderr, '');
  assert.match(r.stdout.trim(), /^fail /);
});

test('--probe cleans up its temporary directory', (t) => {
  const env = makeSandbox(t, { healthy: true });
  const r = runUpdate(env, ['--probe', 'direct']);
  assert.equal(r.status, 0, `stderr=${r.stderr}`);
  const leftovers = fs.readdirSync(env.tmpDir).filter((n) => n.startsWith('open-box-probe'));
  assert.deepEqual(leftovers, []);
});
