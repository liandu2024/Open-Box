import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const repo = fileURLToPath(new URL('../../', import.meta.url))
const installer = path.join(repo, 'docker/install.sh')
const helper = path.join(repo, 'docker/bin/panel-port')
// The installer runs with a fake Linux Docker host. It must never touch the
// developer's daemon, LAN, containers or configuration during unit tests.
const cli = `#!${process.execPath}
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto');
const command = path.basename(process.argv[1]), args = process.argv.slice(2);
const file = process.env.TEST_DOCKER_STATE, state = JSON.parse(fs.readFileSync(file));
const save = () => fs.writeFileSync(file, JSON.stringify(state));
const fail = () => { save(); process.exit(1) };
const output = value => { console.log(value); save(); process.exit(0) };
state.calls.push([command, ...args]);
const option = key => args[args.indexOf(key) + 1];
const last = args.at(-1);
if (command === 'uname') output('Linux');
if (command === 'sleep') output('');
if (command === 'ip') {
 if (args.includes('default')) output('default via 192.168.1.1 dev eth0');
 if (args.includes('scope')) output('192.168.1.0/24 proto kernel scope link src 192.168.1.100');
 if (args.includes('addr')) output('2: eth0 inet 192.168.1.100/24 scope global eth0');
 output('2: eth0: <UP>');
}
if (command === 'sha256sum') output(crypto.createHash('sha256').update(fs.readFileSync(last)).digest('hex') + '  ' + last);
if (command === 'curl') {
 if (state.offline) fail();
 const url = args.find(arg => arg.startsWith('https:') || arg.startsWith('http:'));
 if (!url) fail();
 const outIdx = args.indexOf('-o');
 const dest = outIdx >= 0 ? args[outIdx + 1] : null;
 if ((state.failSources || []).some(prefix => url.startsWith(prefix))) fail();
 const isHead = args.includes('-sI') || args.includes('-I');
 if (isHead && url.endsWith('/releases/latest')) {
  const tag = state.latestTag || 'v0.1.325';
  output('HTTP/2 302\\r\\nlocation: https://github.com/liandu2024/Open-Box/releases/tag/' + tag + '\\r\\n\\r\\n');
 }
 if (url.endsWith('/update.sh.sha256')) {
  const missing = (state.missingUpdateShaTags || []).some(t => url.includes('/' + t + '/'));
  if (missing) fail();
  const body = crypto.createHash('sha256').update('#!/bin/sh\\n').digest('hex') + '  update.sh\\n';
  if (dest) { fs.writeFileSync(dest, body); output(''); }
  output(body.trimEnd());
 }
 if (url.endsWith('/releases.atom')) {
  const tags = state.atomTags || ['v0.1.325'];
  const body = '<feed>' + tags.map(t => '<link href="https://github.com/liandu2024/Open-Box/releases/tag/' + t + '"/>').join('') + '</feed>';
  if (dest) { fs.writeFileSync(dest, body); output(''); }
  output(body);
 }
 if (url.endsWith('.sha256')) {
  const body = crypto.createHash('sha256').update('test image').digest('hex') + '  image.tar.gz\\n';
  if (dest) { fs.writeFileSync(dest, body); output(''); }
  output(body.trimEnd());
 }
 if ((state.corruptArchiveSources || []).some(prefix => url.startsWith(prefix))) {
  if (dest) { fs.writeFileSync(dest, '<html>200 error page</html>'); output(''); }
  output('<html>200 error page</html>');
 }
 if (dest) { fs.writeFileSync(dest, 'test image'); output(''); }
 output('test image');
}
if (command !== 'docker') fail();
if (args[0] === 'info') output(option('--format').includes('OSType') ? 'linux' : state.arch);
if (args[0] === 'image' && args[1] === 'inspect') { if (!state.images[last]) fail(); output(args.includes('--format') ? state.images[last] : '[]') }
if (args[0] === 'load') { state.images['open-box:0.1.325'] = state.arch; output('Loaded image: open-box:0.1.325') }
if (args[0] === 'container' && args[1] === 'inspect') { if (!state.containers[last]) fail(); output('[]') }
if (args[0] === 'inspect') {
 const c = state.containers[last]; if (!c) fail(); const format = option('--format');
 if (format.includes('State.Running')) output(String(c.running));
 const key = format.match(/Labels "([^"]+)"/)[1]; output(c.labels[key] || '');
}
if (args[0] === 'network') {
 if (args[1] === 'inspect') { const n = state.networks[last]; if (!n) fail(); output(args.includes('--format') ? [n.driver,n.parent,n.subnet,n.gateway].join(' ') : '[]') }
 if (args[1] === 'create') { state.networks[last] = {driver:option('-d'),parent:option('-o').split('=')[1],subnet:option('--subnet'),gateway:option('--gateway')}; output('network-id') }
 if (args[1] === 'disconnect') { state.containers[last].network = ''; output('') }
 if (args[1] === 'connect') { const c = state.containers[last]; c.network = args.at(-2); c.ip = option('--ip'); output('') }
}
if (args[0] === 'stop' || args[0] === 'start') { state.containers[last].running = args[0] === 'start'; output(last) }
if (args[0] === 'rename') { state.containers[last] = state.containers[args[1]]; delete state.containers[args[1]]; output('') }
if (args[0] === 'rm') { delete state.containers[last]; output(last) }
if (args[0] === 'run') {
 const labels = {}; for (let i=0;i<args.length;i++) if (args[i] === '--label') { const at=args[i+1].indexOf('='); labels[args[i+1].slice(0,at)] = args[i+1].slice(at+1) }
 const name = option('--name'); if (state.containers[name]) fail();
 // Stopped containers reserve their static IP until disconnected.
 if (Object.values(state.containers).some(c => c.network === option('--network') && c.ip === option('--ip'))) fail();
 state.containers[name] = { image:last, running:true, labels, network:option('--network'), ip:option('--ip'), args };
 output('container-id');
}
if (args[0] === 'exec') { const c = state.containers[args[1]]; if (!c || !c.running || state.failedImages.includes(c.image)) fail(); output('{"ok":true}') }
fail();
`
const setup = (t, { arch = 'amd64', offline = true } = {}) => {
  const temp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'openbox-docker-install-')))
  t.after(() => fs.rmSync(temp, { recursive: true, force: true }))
  const bin = path.join(temp, 'bin'), dir = path.join(temp, 'installation'), file = path.join(temp, 'state.json')
  fs.mkdirSync(bin)
  for (const command of ['docker', 'ip', 'uname', 'curl', 'sleep', 'sha256sum']) fs.writeFileSync(path.join(bin, command), cli, { mode: 0o755 })
  const initial = { arch, offline, calls: [], images: { 'open-box:local-test': arch }, networks: {}, containers: {}, failedImages: [] }
  fs.writeFileSync(file, JSON.stringify(initial))
  const state = () => JSON.parse(fs.readFileSync(file))
  const setState = (s) => fs.writeFileSync(file, JSON.stringify(s))
  const run = (args = [], extraEnv = {}) => spawnSync('sh', [installer, '--dir', dir, ...args], { encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, TEST_DOCKER_STATE: file, ...extraEnv } })
  return { temp, dir, file, run, state, setState }
}
const success = r => assert.equal(r.status, 0, r.stdout + r.stderr)
const firstInstall = h => success(h.run(['--offline', '--image', 'open-box:local-test', '--ip', '192.168.1.2']))

test('fresh x64 and arm64 installs infer LAN settings, use 3036 and stay offline', t => {
  for (const arch of ['amd64', 'arm64']) {
    const h = setup(t, { arch }); firstInstall(h)
    const s = h.state(), c = s.containers['open-box']
    assert.equal(c.ip, '192.168.1.2')
    assert.deepEqual(s.networks['open-box-lan'], { driver:'macvlan', parent:'eth0', subnet:'192.168.1.0/24', gateway:'192.168.1.1' })
    assert.ok(c.args.includes('OPENBOX_PANEL_PORT=3036'))
    assert.equal(c.args[c.args.indexOf('--pull') + 1], 'never')
    assert.ok(c.args.includes(`${h.dir}/data:/opt/open-box/data`))
    assert.equal(s.calls.filter(c => c[0] === 'curl').length, 0)
    assert.equal(fs.statSync(path.join(h.dir, 'install.env')).mode & 0o777, 0o600)
    assert.equal(fs.existsSync(path.join(h.dir, '.install.lock')), false)
  }
})

test('online install selects the architecture, checks SHA256 and loads the release image', t => {
  const h = setup(t, { arch:'arm64', offline:false })
  success(h.run(['--ip','192.168.1.2','--driver','ipvlan']))
  assert.equal(h.state().containers['open-box'].image, 'open-box:0.1.325')
  const curlUrls = h.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(!curlUrls.some(u => u.includes('api.github.com')), 'docker/install.sh 不应再访问 api.github.com')
  assert.ok(curlUrls.some(u => u === 'https://github.com/liandu2024/Open-Box/releases/latest'))
  assert.ok(curlUrls.some(u => u === 'https://github.com/liandu2024/Open-Box/releases/download/v0.1.325/update.sh.sha256'))
  assert.ok(curlUrls.some(u => u.endsWith('/open-box-v0.1.325-docker-linux-arm64.tar.gz')))
  assert.ok(h.state().calls.some(c => c[0] === 'sha256sum'))
  assert.equal(h.state().networks['open-box-lan'].driver, 'ipvlan')
})

test('online install skips client-only Latest via releases.atom, falls back to builtin mirrors on network or checksum failure', t => {
  // 1) releases/latest 指向无 update.sh.sha256 的客户端版本 + 直连完全不通 -> 自动切内置镜像并从 releases.atom 选出有效路由器版
  const h1 = setup(t, { arch: 'amd64', offline: false })
  const s1 = h1.state()
  s1.failSources = ['https://github.com/']
  s1.latestTag = 'v0.1.347.1'
  s1.atomTags = ['v0.1.347.1', 'v0.1.350', 'v0.1.325']
  s1.missingUpdateShaTags = ['v0.1.350']
  h1.setState(s1)
  success(h1.run(['--ip', '192.168.1.2']))
  assert.equal(h1.state().containers['open-box'].image, 'open-box:0.1.325')
  const urls1 = h1.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(urls1.some(u => u === 'https://ghfast.top/https://github.com/liandu2024/Open-Box/releases.atom'))
  assert.ok(urls1.some(u => u === 'https://ghfast.top/https://github.com/liandu2024/Open-Box/releases/download/v0.1.325/open-box-v0.1.325-docker-linux-x64.tar.gz'))

  // 2) 指定 --version 时直连下载 sha256 / 镜像包失败（network fail）应自动切内置镜像
  const hNet = setup(t, { arch: 'amd64', offline: false })
  const sNet = hNet.state()
  sNet.failSources = ['https://github.com/']
  hNet.setState(sNet)
  success(hNet.run(['--version', 'v0.1.325', '--ip', '192.168.1.2']))
  assert.equal(hNet.state().containers['open-box'].image, 'open-box:0.1.325')
  const urlsNet = hNet.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(urlsNet.some(u => u === 'https://ghfast.top/https://github.com/liandu2024/Open-Box/releases/download/v0.1.325/open-box-v0.1.325-docker-linux-x64.tar.gz'))

  // 3) 直连与首个镜像返回 200 HTML/损坏镜像（SHA256 校验失败）-> 自动切下一个镜像完成校验和加载
  const h2 = setup(t, { arch: 'amd64', offline: false })
  const s2 = h2.state()
  s2.corruptArchiveSources = ['https://github.com/', 'https://ghfast.top/']
  h2.setState(s2)
  success(h2.run(['--ip', '192.168.1.2']))
  assert.equal(h2.state().containers['open-box'].image, 'open-box:0.1.325')
  const urls2 = h2.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(urls2.some(u => u === 'https://gh-proxy.com/https://github.com/liandu2024/Open-Box/releases/download/v0.1.325/open-box-v0.1.325-docker-linux-x64.tar.gz'))
})

test('docker/install.sh --mirror <自定义前缀> 严格单源隔离，失败不回退真实 GitHub 或内置镜像', t => {
  const custom = 'https://custom.mirror.test'
  const hOk = setup(t, { arch: 'amd64', offline: false })
  success(hOk.run(['--mirror', custom, '--ip', '192.168.1.2']))
  const okUrls = hOk.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(okUrls.length >= 4)
  assert.ok(okUrls.every(u => u.startsWith(`${custom}/https://github.com/`)), okUrls.join('\n'))

  const hFail = setup(t, { arch: 'amd64', offline: false })
  const sf = hFail.state()
  sf.failSources = [custom]
  hFail.setState(sf)
  const res = hFail.run(['--mirror', custom, '--ip', '192.168.1.2'])
  assert.notEqual(res.status, 0)
  const failUrls = hFail.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(failUrls.length >= 1)
  assert.ok(failUrls.every(u => u.startsWith(`${custom}/https://github.com/`)), failUrls.join('\n'))
  assert.ok(!failUrls.some(u => u.startsWith('https://github.com/') || u.includes('ghfast.top') || u.includes('gh-proxy.com')))
})

test('docker/install.sh 复用白名单 OPENBOX_ADOPTED_SOURCE、拒绝非白名单并服从 --direct/--mirror', t => {
  // 1) 白名单内置镜像在 auto 模式下优先复用（跳过直连）
  const hAdopt = setup(t, { arch: 'amd64', offline: false })
  success(hAdopt.run(['--ip', '192.168.1.2'], { OPENBOX_ADOPTED_SOURCE: 'https://gh-proxy.com' }))
  const adoptUrls = hAdopt.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(adoptUrls.length >= 4)
  assert.ok(adoptUrls[0].startsWith('https://gh-proxy.com/'), adoptUrls[0])

  // 2) 非白名单外部 URL 必须被忽略（仍走直连优先）
  const hEvil = setup(t, { arch: 'amd64', offline: false })
  success(hEvil.run(['--ip', '192.168.1.2'], { OPENBOX_ADOPTED_SOURCE: 'https://evil.example' }))
  const evilUrls = hEvil.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(evilUrls[0].startsWith('https://github.com/'), evilUrls[0])
  assert.ok(!evilUrls.some(u => u.includes('evil.example')))

  // 3) 显式 --direct 忽略 OPENBOX_ADOPTED_SOURCE
  const hDirect = setup(t, { arch: 'amd64', offline: false })
  success(hDirect.run(['--direct', '--ip', '192.168.1.2'], { OPENBOX_ADOPTED_SOURCE: 'https://gh-proxy.com' }))
  const directUrls = hDirect.state().calls.filter(c => c[0] === 'curl').map(c => c.find(a => a.startsWith('http')))
  assert.ok(directUrls.every(u => u.startsWith('https://github.com/')), directUrls.join('\n'))
})

test('reinstall keeps legacy ports and data, releases the old static IP and removes only its backup', t => {
  const h = setup(t)
  fs.mkdirSync(path.join(h.dir, 'data'), {recursive:true})
  fs.writeFileSync(path.join(h.dir,'data/panel-port'),'2026\n')
  fs.writeFileSync(path.join(h.dir,'data/user-state'),'preserve')
  firstInstall(h)
  const before = fs.readFileSync(path.join(h.dir,'install.env'),'utf8')
  success(h.run(['--offline']))
  assert.ok(h.state().containers['open-box'].args.includes('OPENBOX_PANEL_PORT=2026'))
  assert.equal(fs.readFileSync(path.join(h.dir,'data/user-state'),'utf8'),'preserve')
  assert.equal(fs.readFileSync(path.join(h.dir,'install.env'),'utf8'), before)
  assert.deepEqual(Object.keys(h.state().containers), ['open-box'])
  assert.ok(h.state().calls.some(c => c[0] === 'docker' && c[1] === 'network' && c[2] === 'disconnect'))
  success(h.run(['--offline','--port','3037']))
  assert.ok(h.state().containers['open-box'].args.includes('OPENBOX_PANEL_PORT=3037'))
  success(h.run(['--offline']))
  assert.ok(h.state().containers['open-box'].args.includes('OPENBOX_PANEL_PORT=3037'))
})

test('a failed fresh install removes its container, preserves data and allows retrying with the same name and IP', t => {
  const h = setup(t)
  fs.mkdirSync(path.join(h.dir, 'data'), { recursive: true })
  fs.mkdirSync(path.join(h.dir, 'etc'), { recursive: true })
  fs.writeFileSync(path.join(h.dir, 'data/user-state'), 'preserve-fresh')
  fs.writeFileSync(path.join(h.dir, 'etc/custom.conf'), 'keep-etc')
  const s = h.state()
  s.images['open-box:bad'] = 'amd64'
  s.failedImages.push('open-box:bad')
  h.setState(s)

  const failed = h.run(['--offline', '--image', 'open-box:bad', '--ip', '192.168.1.2'])
  assert.notEqual(failed.status, 0)
  assert.deepEqual(Object.keys(h.state().containers), [])
  assert.ok(h.state().calls.some(c => c[0] === 'docker' && c[1] === 'rm' && c.includes('open-box')))
  assert.equal(fs.existsSync(path.join(h.dir, 'install.env')), false)
  assert.equal(fs.existsSync(path.join(h.dir, 'install.env.tmp')), false)
  assert.equal(fs.existsSync(path.join(h.dir, '.install.lock')), false)
  assert.equal(fs.readFileSync(path.join(h.dir, 'data/user-state'), 'utf8'), 'preserve-fresh')
  assert.equal(fs.readFileSync(path.join(h.dir, 'etc/custom.conf'), 'utf8'), 'keep-etc')

  // Retrying with a healthy image reuses the exact same container name and static IP.
  success(h.run(['--offline', '--image', 'open-box:local-test', '--ip', '192.168.1.2']))
  const c = h.state().containers['open-box']
  assert.equal(c.image, 'open-box:local-test')
  assert.equal(c.running, true)
  assert.equal(c.network, 'open-box-lan')
  assert.equal(c.ip, '192.168.1.2')
  assert.equal(fs.readFileSync(path.join(h.dir, 'data/user-state'), 'utf8'), 'preserve-fresh')
  assert.equal(fs.readFileSync(path.join(h.dir, 'etc/custom.conf'), 'utf8'), 'keep-etc')
  assert.equal(fs.existsSync(path.join(h.dir, 'install.env')), true)
  assert.equal(fs.existsSync(path.join(h.dir, '.install.lock')), false)
})

test('a fresh install never removes or modifies a foreign container with the same name', t => {
  const h = setup(t)
  const s = h.state()
  s.containers['open-box'] = {
    image: 'foreign:1',
    running: true,
    labels: { 'com.openbox.install-dir': '/someone-else' },
    network: 'bridge',
    ip: '172.17.0.2',
    args: [],
  }
  h.setState(s)

  const res = h.run(['--offline', '--image', 'open-box:local-test', '--ip', '192.168.1.2'])
  assert.notEqual(res.status, 0)
  assert.equal(h.state().containers['open-box'].image, 'foreign:1')
  assert.equal(h.state().containers['open-box'].running, true)
  assert.ok(!h.state().calls.some(c => c[0] === 'docker' && ['rm', 'stop', 'rename', 'run'].includes(c[1])))
  assert.equal(fs.existsSync(path.join(h.dir, 'install.env')), false)
  assert.equal(fs.existsSync(path.join(h.dir, '.install.lock')), false)
})

test('a failed upgrade restores the old image, running/stopped state, IP and installer metadata', t => {
  for (const running of [true,false]) {
    const h = setup(t); firstInstall(h)
    const s = h.state(); s.containers['open-box'].running = running
    s.images['open-box:bad'] = 'amd64'; s.failedImages.push('open-box:bad'); h.setState(s)
    const before = fs.readFileSync(path.join(h.dir,'install.env'),'utf8')
    const result = h.run(['--offline','--image','open-box:bad'])
    assert.notEqual(result.status,0)
    const c = h.state().containers['open-box']
    assert.equal(c.image,'open-box:local-test')
    assert.equal(c.running,running)
    assert.equal(c.network,'open-box-lan')
    assert.equal(c.ip,'192.168.1.2')
    assert.equal(fs.readFileSync(path.join(h.dir,'install.env'),'utf8'), before)
    assert.deepEqual(Object.keys(h.state().containers),['open-box'])
    assert.equal(fs.existsSync(path.join(h.dir,'.install.lock')), false)
  }
})

test('bad archives, foreign containers and conflicting networks do not replace an existing installation', t => {
  const h = setup(t); firstInstall(h)
  const archive = path.join(h.temp,'image.tar.gz')
  fs.writeFileSync(archive,'corrupted'); fs.writeFileSync(`${archive}.sha256`,'0'.repeat(64))
  const count = h.state().calls.length
  assert.notEqual(h.run(['--offline','--archive',archive]).status,0)
  assert.ok(!h.state().calls.slice(count).some(c => c[0] === 'docker' && ['load','stop','run','rm','rename'].includes(c[1])))
  let s = h.state(); s.containers['open-box'].labels['com.openbox.install-dir']='/someone-else'; h.setState(s)
  assert.notEqual(h.run(['--offline','--image','open-box:local-test']).status,0)
  assert.equal(h.state().containers['open-box'].running,true)
  s = h.state(); s.containers['open-box'].labels['com.openbox.install-dir']=h.dir; s.networks['open-box-lan'].parent='other-interface'; h.setState(s)
  assert.notEqual(h.run(['--offline','--image','open-box:local-test']).status,0)
  assert.equal(h.state().containers['open-box'].running,true)
})

test('panel port selection shares entrypoint and healthcheck defaults while preserving old volumes', t => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(),'openbox-docker-port-'))
  t.after(() => fs.rmSync(temp,{recursive:true,force:true}))
  fs.mkdirSync(path.join(temp,'data'))
  const readPort = port => spawnSync('sh',['-c','. "$1"; printf "%s" "$PORT"','sh',helper],{encoding:'utf8',env:{...process.env,OPENBOX_ROOT:temp,OPENBOX_PANEL_PORT:port}})
  assert.equal(readPort('').stdout,'3036')
  fs.writeFileSync(path.join(temp,'data/panel-port'),'2026\n')
  assert.equal(readPort('').stdout,'2026')
  assert.equal(readPort('3037').stdout,'3037')
  for (const port of ['0','03036','65536','3036;echo unsafe','53','7853','7854','7891','9095']) assert.notEqual(readPort(port).status,0)
})
