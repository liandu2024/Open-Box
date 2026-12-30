import assert from 'node:assert/strict'
import { spawn, execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { accessSync, appendFileSync, closeSync, constants, existsSync, fstatSync, openSync, readFileSync, readdirSync, statSync } from 'node:fs'
import { setTimeout as delay } from 'node:timers/promises'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

// Run in a disposable container with --entrypoint node; never against a live gateway.
// See scripts/release-verify/README.md for the isolated /verify mount and command.
const file = '/tmp/openbox-core.log'
const helper = '/opt/open-box/docker/bin/openbox-log-rotate'
const logread = '/opt/open-box/docker/bin/logread'
const isolation = 'requires a disposable Open-Box Docker container with --network none and --entrypoint /verify/node'
const checkContainer = () => {
  assert.equal(fileURLToPath(import.meta.url), '/verify/docker-log-rotation.test.mjs', isolation)
  assert.ok(existsSync('/.dockerenv'), isolation)
  const command = readFileSync('/proc/1/cmdline', 'utf8').split('\0')
  assert.deepEqual(command.slice(0, 3), ['/verify/node', '--test', '/verify/docker-log-rotation.test.mjs'], isolation)
  assert.deepEqual(readdirSync('/sys/class/net'), ['lo'], isolation)
  const mounts = readFileSync('/proc/self/mountinfo', 'utf8').trim().split('\n').map(line => line.split(' '))
  assert.ok(mounts.some(fields => fields[4] === '/verify' && fields[5].split(',').includes('ro')), isolation)
  assert.ok(!mounts.some(fields => fields[4] === '/tmp' || fields[4].startsWith('/tmp/')), 'refusing a mounted /tmp')
  assert.equal(existsSync('/tmp/openbox-core.pid'), false, 'must run in a disposable container')
  for (const name of ['/tmp/openbox-panel.pid', '/tmp/openbox-supervisor.pid', '/tmp/openbox-logrotate.status', ...[1, 2, 3].map(n => `${file}.${n}`)]) {
    assert.ok(!existsSync(name), `unexpected existing runtime file ${name}`)
  }
  for (const program of [helper, logread]) {
    assert.ok(statSync(program).isFile(), `expected an executable at ${program}`)
    accessSync(program, constants.X_OK)
  }
  accessSync('/opt/open-box/docker/core-logrotate.conf', constants.R_OK)
  execFileSync('/bin/sh', ['-c', 'command -v logrotate'])
}

// Register close before waiting for startup. A failed spawn emits error and
// close, but no exit. A process that has already closed needs no second wait.
const start = async (children, program, args, options) => {
  const child = spawn(program, args, options)
  const closed = new Promise(resolve => child.once('close', resolve))
  children.push(async () => {
    if (child.pid && child.exitCode === null && child.signalCode === null) child.kill('SIGTERM')
    const force = setTimeout(() => {
      if (child.pid && child.exitCode === null && child.signalCode === null) child.kill('SIGKILL')
    }, 2000)
    try { await closed } finally { clearTimeout(force) }
  })
  await once(child, 'spawn')
  return child
}

const fill = () => appendFileSync(file, `${'x'.repeat(6 * 1024 * 1024)}\n`)
const waitFor = async (predicate) => {
  for (let i = 0; i < 150; i++) { if (predicate()) return; await delay(100) }
  assert.fail('rotation did not occur within 15 seconds')
}

test('runtime rotation preserves the open writer, bounds archives and keeps recent diagnostics', {
  skip: process.platform !== 'linux' && isolation,
}, async () => {
  checkContainer()
  const children = []
  const fd = openSync(file, 'ax', 0o600)
  try {
    const inode = fstatSync(fd).ino
    const writer = await start(children, process.execPath, ['-e', `const fs=require('node:fs');let i=0;setInterval(()=>fs.writeSync(3,'live-'+(++i)+'\\n'),20)`], {
      stdio: ['ignore', 'ignore', 'ignore', fd],
    })
    const worker = await start(children, helper, [], {
      stdio: ['ignore', 'ignore', 'pipe'],
      env: { ...process.env, OPENBOX_CORE_LOG: file, OPENBOX_LOG_ROTATE_INTERVAL: '1' },
    })
    const errors = []
    worker.stderr.on('data', (chunk) => errors.push(chunk.toString()))
    await delay(200)
    fill()
    appendFileSync(file, 'sing-box[123]: FATAL fixture-before-rotation\n')
    await waitFor(() => existsSync(`${file}.1`))
    assert.equal(statSync(file).ino, inode)
    assert.ok(execFileSync(logread, { encoding: 'utf8' }).includes('FATAL fixture-before-rotation'))
    const first = readFileSync(file, 'utf8')
    await delay(150)
    assert.notEqual(readFileSync(file, 'utf8'), first, 'the same writer must keep writing after truncation')
    for (let n = 0; n < 3; n++) {
      fill()
      appendFileSync(file, `round-${n}\n`)
      execFileSync(helper, ['once'])
    }
    assert.ok(existsSync(`${file}.1`) && existsSync(`${file}.2`))
    assert.equal(existsSync(`${file}.3`), false)
    assert.equal(statSync(file).ino, inode)
    assert.ok(execFileSync(logread).length <= 262144)
    appendFileSync(file, 'sing-box[124]: FATAL fixture-after-rotation\n')
    assert.ok(execFileSync(logread, { encoding: 'utf8' }).includes('FATAL fixture-after-rotation'))
    assert.equal(worker.exitCode, null)
    assert.equal(writer.exitCode, null)
    assert.equal(worker.signalCode, null)
    assert.equal(writer.signalCode, null)
    assert.deepEqual(errors, [])
  } finally {
    closeSync(fd)
    await Promise.all(children.map(stop => stop()))
  }
})
