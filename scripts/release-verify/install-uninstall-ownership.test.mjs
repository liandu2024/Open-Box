// Regression tests: install.sh / uninstall.sh must not delete or overwrite files
// and symlinks that do not belong to Open-Box.
// Run: node --test scripts/release-verify/install-uninstall-ownership.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');

const bashBin = process.platform === 'win32' ? 'C:\\Program Files\\Git\\bin\\bash.exe' : 'sh';
const p = (s) => {
  const n = s.replace(/\\/g, '/');
  return process.platform === 'win32' ? n.replace(/^([A-Za-z]):/, (_, d) => '/' + d.toLowerCase()) : n;
};

function readScript(name) {
  return fs.readFileSync(path.join(repoRoot, 'scripts', name), 'utf8').replace(/\r\n/g, '\n');
}

// Extract `name() { ... }` up to the closing brace at column 0.
function extractFunc(src, name) {
  const start = src.indexOf(`\n${name}() {`);
  assert.notEqual(start, -1, `${name} not found`);
  const rest = src.slice(start + 1);
  const end = rest.search(/\n\}\n/);
  assert.notEqual(end, -1, `${name} closing brace not found`);
  return rest.slice(0, end + 2);
}

// Extract a top-level `if ...` block balancing `if` and `fi` lines.
function extractIfBlock(src, anchorLine) {
  const lines = src.split('\n');
  const idx = lines.findIndex((l) => l.includes(anchorLine));
  assert.notEqual(idx, -1, `anchor not found: ${anchorLine}`);
  const out = [];
  let depth = 0;
  for (let i = idx; i < lines.length; i++) {
    const l = lines[i];
    out.push(l);
    if (/^\s*(if\s|if$)/.test(l)) depth += 1;
    // count standalone `fi` lines only; our blocks put then/fi on their own lines
    if (/^\s*fi\s*;?\s*$/.test(l)) {
      depth -= 1;
      if (depth === 0) return out.join('\n');
    }
  }
  throw new Error(`unclosed block for ${anchorLine}`);
}

function runSh(script, extraEnv = {}) {
  const env = {
    PATH: process.platform === 'win32' ? 'C:\\Program Files\\Git\\usr\\bin;C:\\Program Files\\Git\\mingw64\\bin' : '/usr/bin:/bin',
    MSYS: 'winsymlinks:nativestrict',
    ...extraEnv,
  };
  return spawnSync(bashBin, ['-c', script], { env, encoding: 'utf8' });
}

function mkTmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ob-own-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function canCreateSymlink(dir) {
  try {
    const target = path.join(dir, 'target-check');
    fs.writeFileSync(target, 'x');
    const link = path.join(dir, 'link-check');
    fs.symlinkSync(target, link);
    const ok = fs.lstatSync(link).isSymbolicLink();
    fs.unlinkSync(link);
    fs.unlinkSync(target);
    return ok;
  } catch {
    return false;
  }
}

test('check_existing_install refuses to wipe a non-Open-Box directory (incl. dotfiles)', (t) => {
  const dir = mkTmp(t);
  const installRoot = path.join(dir, 'open-box');
  fs.mkdirSync(path.join(installRoot, '.git'), { recursive: true });
  fs.writeFileSync(path.join(installRoot, '.git', 'HEAD'), 'ref: main');
  fs.writeFileSync(path.join(installRoot, 'docker-compose.yml'), 'services: {}');

  const func = extractFunc(readScript('install.sh'), 'check_existing_install');
  const sh = [
    'set -eu',
    'PLATFORM=openwrt',
    `INSTALL_ROOT='${p(installRoot)}'`,
    'info() { echo "info: $*"; }',
    'warn() { echo "warn: $*" >&2; }',
    'safe_rm_rf() { rm -rf -- "$1"; }',
    'die() { echo "die: $*" >&2; exit 1; }',
    func,
    'check_existing_install',
  ].join('\n');
  const r = runSh(sh);
  assert.notEqual(r.status, 0, `unexpectedly succeeded: ${r.stdout}`);
  assert.ok(r.stderr.includes('die:'), `expected refusal, stderr=${r.stderr}`);
  assert.equal(fs.readFileSync(path.join(installRoot, '.git', 'HEAD'), 'utf8'), 'ref: main');
  assert.ok(fs.existsSync(path.join(installRoot, 'docker-compose.yml')));
});

test('check_existing_install cleans real partial Open-Box leftovers and preserves data', (t) => {
  const dir = mkTmp(t);
  const installRoot = path.join(dir, 'open-box');
  fs.mkdirSync(path.join(installRoot, 'bin'), { recursive: true });
  fs.mkdirSync(path.join(installRoot, 'data'), { recursive: true });
  fs.writeFileSync(path.join(installRoot, 'meta.json'), '{"version":"v0.1.500"}');
  fs.writeFileSync(path.join(installRoot, 'bin', 'sing-box'), 'partial');
  fs.writeFileSync(path.join(installRoot, 'data', 'keep.db'), 'keep');

  const func = extractFunc(readScript('install.sh'), 'check_existing_install');
  const sh = [
    'set -eu',
    'PLATFORM=openwrt',
    `INSTALL_ROOT='${p(installRoot)}'`,
    'info() { echo "info: $*"; }',
    'warn() { echo "warn: $*" >&2; }',
    'safe_rm_rf() { rm -rf -- "$1"; }',
    'die() { echo "die: $*" >&2; exit 1; }',
    func,
    'check_existing_install',
  ].join('\n');
  const r = runSh(sh);
  assert.equal(r.status, 0, `stderr=${r.stderr}`);
  assert.ok(fs.existsSync(path.join(installRoot, 'data', 'keep.db')));
  assert.ok(!fs.existsSync(path.join(installRoot, 'bin')));
  assert.ok(!fs.existsSync(path.join(installRoot, 'meta.json')));
});

test('check_existing_install tolerates an empty dir or data-only dir', (t) => {
  const dir = mkTmp(t);
  for (const kind of ['empty', 'data-only']) {
    const installRoot = path.join(dir, kind);
    fs.mkdirSync(installRoot, { recursive: true });
    if (kind === 'data-only') fs.writeFileSync(path.join(installRoot, 'data'), 'not a dir but named data');
    const func = extractFunc(readScript('install.sh'), 'check_existing_install');
    const sh = [
      'set -eu',
      'PLATFORM=openwrt',
      `INSTALL_ROOT='${p(installRoot)}'`,
      'info() { echo "info: $*"; }',
      'warn() { echo "warn: $*" >&2; }',
      'safe_rm_rf() { rm -rf -- "$1"; }',
      'die() { echo "die: $*" >&2; exit 1; }',
      func,
      'check_existing_install',
    ].join('\n');
    const r = runSh(sh);
    assert.equal(r.status, 0, `kind=${kind} stderr=${r.stderr}`);
  }
});

test('install.sh does not overwrite someone else\'s CLI symlink or file', (t) => {
  const block = extractIfBlock(readScript('install.sh'), 'if [ -f "$INSTALL_ROOT/openwrt/bin/open-box" ]; then');
  const sh = [
    'set -eu',
    'T=$(mktemp -d)',
    'trap \'rm -rf "$T"\' EXIT',
    'mkdir -p "$T/install/openwrt/bin"',
    'echo "#!/bin/sh" > "$T/install/openwrt/bin/open-box"',
    'INSTALL_ROOT="$T/install"',
    'warn() { echo "warn: $*"; }',
    // Case 1: regular file at CLI_LINK is untouched
    'CLI_LINK="$T/cli-regular"',
    'echo OTHER > "$CLI_LINK"',
    block,
    '[ "$(cat "$CLI_LINK")" = "OTHER" ] || { echo "regular file overwritten"; exit 10; }',
    // Case 2: foreign symlink is not overwritten (if symlinks are permitted)
    'if ln -s "$T/other-tool" "$T/foreign-link" 2>/dev/null && [ -L "$T/foreign-link" ]; then',
    '  echo other > "$T/other-tool"',
    '  CLI_LINK="$T/foreign-link"',
    block,
    '  [ -L "$T/foreign-link" ] || { echo "foreign symlink replaced by file"; exit 11; }',
    '  [ "$(readlink "$T/foreign-link")" = "$T/other-tool" ] || { echo "foreign symlink retargeted"; exit 12; }',
    '  # Case 3: missing CLI_LINK gets a symlink to our CLI',
    '  CLI_LINK="$T/cli-new"',
    block,
    '  [ -L "$T/cli-new" ] || { echo "expected symlink created"; exit 13; }',
    '  [ "$(readlink "$T/cli-new")" = "$INSTALL_ROOT/openwrt/bin/open-box" ] || { echo "wrong target"; exit 14; }',
    'else',
    '  echo "symlink creation unavailable; tested regular file protection only" >&2',
    'fi',
  ].join('\n');
  const r = runSh(sh);
  assert.equal(r.status, 0, `stderr=${r.stderr} stdout=${r.stdout}`);
});

test('uninstall.sh only removes CLI symlinks pointing to $INSTALL_ROOT/openwrt/bin/open-box', (t) => {
  const src = readScript('uninstall.sh');
  const b1 = extractIfBlock(src, 'if [ -L /usr/local/bin/open-box ] &&').replaceAll('/usr/local/bin/open-box', '$U1');
  const b2 = extractIfBlock(src, 'if [ -L /usr/bin/open-box ] &&').replaceAll('/usr/bin/open-box', '$U2');
  const lines = [
    'set -eu',
    'T=$(mktemp -d)',
    'trap \'rm -rf "$T"\' EXIT',
    'INSTALL_ROOT="$T/install"',
    'mkdir -p "$INSTALL_ROOT/openwrt/bin"',
    'echo own > "$INSTALL_ROOT/openwrt/bin/open-box"',
    'echo other > "$T/other-tool"',
    'U1="$T/usr-local-bin-open-box"',
    'U2="$T/usr-bin-open-box"',
    'ln -s "$T/other-tool" "$U1" 2>/dev/null || { echo "symlink creation not permitted, skipping"; exit 0; }',
    'if ! [ -L "$U1" ]; then echo "ln -s fell back to copy, skipping"; exit 0; fi',
    'ln -s "$INSTALL_ROOT/openwrt/bin/open-box" "$U2"',
    b1,
    b2,
    '[ -L "$U1" ] || { echo "foreign symlink was deleted"; exit 20; }',
    '[ ! -L "$U2" ] || { echo "own symlink was not removed"; exit 21; }',
    'echo REG > "$U2"',
    b1,
    b2,
    '[ "$(cat "$U2")" = "REG" ] || { echo "regular file deleted"; exit 22; }',
  ];
  const r = runSh(lines.join('\n'));
  assert.equal(r.status, 0, `stderr=${r.stderr} stdout=${r.stdout}`);
});
