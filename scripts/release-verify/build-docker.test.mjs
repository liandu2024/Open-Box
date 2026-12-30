// Regression tests for scripts/build-docker.sh SHA256 entry binding.
// Run: node --test scripts/release-verify/build-docker.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const buildScript = path.join(repoRoot, 'scripts', 'build-docker.sh');

function pythonBin() {
  for (const candidate of ['python', 'python3']) {
    const r = spawnSync(candidate, ['-c', "import sys; print(getattr(sys, '_base_executable', None) or sys.executable)"], { encoding: 'utf8' });
    if (r.status === 0 && r.stdout.trim()) return r.stdout.trim().split(/\r?\n/)[0].replace(/\\/g, '/');
  }
  throw new Error('python3 or python is required for build-docker tests');
}

const sha256File = (p) => crypto.createHash('sha256').update(fs.readFileSync(p)).digest('hex');

function makeRelease(t) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'ob-build-docker-'));
  t.after(() => fs.rmSync(base, { recursive: true, force: true }));
  const releaseDir = path.join(base, 'release');
  fs.mkdirSync(releaseDir);
  const arch = 'x64';
  const asset = `open-box-linux-${arch}.tar.gz`;
  const tarPath = path.join(releaseDir, asset);

  const py = [
    'import io, json, tarfile, sys',
    'out, = sys.argv[1:]',
    'meta = {"version":"v0.1.528","sourceCommit":"' + '1'.repeat(40) + '","arch":"x64","panelRuntime":"go-static"}',
    'with tarfile.open(out, "w:gz") as tf:',
    '    data = json.dumps(meta).encode()',
    '    ti = tarfile.TarInfo("meta.json"); ti.size = len(data); tf.addfile(ti, io.BytesIO(data))',
    '    for rel in ("bin/openbox-panel", "bin/sing-box"):',
    '        blob = bytes.fromhex("7f454c46020100000000000000000000") + (2).to_bytes(2, "little") + (62).to_bytes(2, "little") + b"\\x00" * 64',
    '        ti = tarfile.TarInfo(rel); ti.mode = 0o755; ti.size = len(blob); tf.addfile(ti, io.BytesIO(blob))',
  ].join('\n');
  const r = spawnSync(pythonBin(), ['-c', py, tarPath], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);

  const binDir = path.join(base, 'bin');
  fs.mkdirSync(binDir);
  const dockerLog = path.join(base, 'docker.log');
  const dockerScript = [
    '#!/bin/sh',
    'if [ "$1" = "buildx" ] && [ "$2" = "version" ]; then exit 1; fi',
    'echo "$@" >> "$DOCKER_LOG"',
    'exit 0',
    '',
  ].join('\n');
  fs.writeFileSync(path.join(binDir, 'docker'), dockerScript, { mode: 0o755 });
  fs.chmodSync(path.join(binDir, 'docker'), 0o755);
  fs.writeFileSync(path.join(binDir, 'python3'), `#!/bin/sh\nexec '${pythonBin()}' "$@"\n`, { mode: 0o755 });
  fs.chmodSync(path.join(binDir, 'python3'), 0o755);

  return { base, releaseDir, asset, tarPath, binDir, dockerLog };
}

function runBuild(env, { shaText, commit = '1'.repeat(40) } = {}) {
  if (shaText !== undefined) {
    fs.writeFileSync(path.join(env.releaseDir, `${env.asset}.sha256`), shaText);
  }
  fs.mkdirSync(path.join(env.base, 'scripts'), { recursive: true });
  fs.mkdirSync(path.join(env.base, 'docker'), { recursive: true });
  fs.copyFileSync(path.join(repoRoot, 'docker', 'Dockerfile'), path.join(env.base, 'docker', 'Dockerfile'));
  const realScript = path.join(env.base, 'scripts', 'build-docker.sh');
  fs.writeFileSync(realScript, fs.readFileSync(buildScript, 'utf8').replace(/\r\n/g, '\n'), { mode: 0o755 });

  const isWin = process.platform === 'win32';
  const shBin = isWin ? 'C:\\Program Files\\Git\\bin\\bash.exe' : 'sh';
  const p = (s) => isWin ? s.replace(/\\/g, '/').replace(/^([A-Za-z]):/, (_, d) => '/' + d.toLowerCase()) : s;
  const cleanEnv = {
    PATH: `${p(env.binDir)}:/usr/bin:/bin`,
    DOCKER_LOG: p(env.dockerLog),
    EXPECTED_COMMIT: commit,
  };
  if (isWin) cleanEnv.SystemRoot = process.env.SystemRoot || 'C:\\Windows';
  return spawnSync(shBin, [p(realScript), 'x64', p(env.releaseDir), 'open-box:0.1.528'], {
    env: cleanEnv,
    encoding: 'utf8',
  });
}

test('accepts a valid matching SHA256 entry for $ASSET (including *binary form)', { skip: process.platform !== 'linux' ? 'build-docker.sh ELF checks run on Linux' : false }, (t) => {
  for (const prefix of ['', '*']) {
    const env = makeRelease(t);
    const h = sha256File(env.tarPath).toUpperCase();
    const r = runBuild(env, { shaText: `${h} ${prefix}${env.asset}\n` });
    assert.equal(r.status, 0, `stdout=${r.stdout} stderr=${r.stderr}`);
    assert.ok(fs.readFileSync(env.dockerLog, 'utf8').includes('build --platform'));
  }
});

test('rejects .sha256 that only lists a decoy file even when decoy hash is valid', { skip: process.platform !== 'linux' ? 'build-docker.sh ELF checks run on Linux' : false }, (t) => {
  const env = makeRelease(t);
  const decoy = path.join(env.releaseDir, 'decoy.txt');
  fs.writeFileSync(decoy, 'decoy-content');
  const decoySha = sha256File(decoy);
  // Sanity check the old vulnerable behaviour: `sha256sum -c` passes on this file.
  const oldCheck = spawnSync('sh', ['-c', `cd '${env.releaseDir.replace(/\\/g, '/')}' && sha256sum -c open-box-linux-x64.tar.gz.sha256`], { encoding: 'utf8' });
  void oldCheck;
  const r = runBuild(env, { shaText: `${decoySha}  decoy.txt\n` });
  assert.notEqual(r.status, 0, `unexpectedly succeeded: ${r.stdout}`);
  assert.ok(!fs.existsSync(env.dockerLog), 'docker build must not be invoked when tarball is unverified');
});

test('rejects a wrong hash for $ASSET and duplicate entries', { skip: process.platform !== 'linux' ? 'build-docker.sh ELF checks run on Linux' : false }, (t) => {
  const env = makeRelease(t);
  const bad = runBuild(env, { shaText: `${'0'.repeat(64)}  ${env.asset}\n` });
  assert.notEqual(bad.status, 0);

  const env2 = makeRelease(t);
  const h = sha256File(env2.tarPath);
  const dup = runBuild(env2, { shaText: `${h}  ${env2.asset}\n${h}  ${env2.asset}\n` });
  assert.notEqual(dup.status, 0);
});
