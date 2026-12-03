'use strict'

const fs = require('node:fs/promises')
const path = require('node:path')
const { spawn } = require('node:child_process')
const { randomUUID } = require('node:crypto')
const { setTimeout: sleep } = require('node:timers/promises')

class DebuggerPipe {
  constructor(read, write) {
    this.write = write
    this.nextId = 0
    this.pending = new Map()
    this.buffer = Buffer.alloc(0)
    read.on('data', chunk => this.receive(chunk))
    read.on('close', () => this.close())
    read.on('error', () => this.close())
    write.on('error', () => this.close())
  }

  receive(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk])
    if (this.buffer.length > 4 * 1024 * 1024) {
      this.close()
      return
    }
    let end
    while ((end = this.buffer.indexOf(0)) !== -1) {
      const packet = this.buffer.subarray(0, end)
      this.buffer = this.buffer.subarray(end + 1)
      let reply
      try { reply = JSON.parse(packet) } catch { continue }
      const entry = this.pending.get(reply.id)
      if (!entry) continue
      clearTimeout(entry.timeout)
      this.pending.delete(reply.id)
      if (reply.error) entry.reject(new Error('Debugger request failed'))
      else entry.resolve(reply.result)
    }
  }

  send(method, params = {}, sessionId) {
    if (this.closed) return Promise.reject(new Error('Debugger disconnected'))
    const id = ++this.nextId
    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        this.pending.delete(id)
        reject(new Error('Debugger request timed out'))
      }, 3500)
      this.pending.set(id, { resolve, reject, timeout })
      this.write.write(JSON.stringify({ id, method, params, sessionId }) + '\0')
    })
  }

  close() {
    this.closed = true
    for (const { reject, timeout } of this.pending.values()) {
      clearTimeout(timeout)
      reject(new Error('Debugger disconnected'))
    }
    this.pending.clear()
  }

  async evaluate(session, expression) {
    const result = await this.send('Runtime.evaluate', {
      expression, awaitPromise: true, returnByValue: true, userGesture: false,
    }, session)
    if (result.exceptionDetails) throw new Error('The application observer could not run')
    return result.result?.value
  }
}

const names = new Set(['dsh', 'antigravity'])
const instance = randomUUID()
const [agent, executable, integrationDirectory] = process.argv.slice(2)
const asset = filename => fs.readFile(path.join(__dirname, filename), 'utf8')

async function buildSources() {
  const [error, state] = await Promise.all([asset('error-summary.cjs'), asset('linked-state.cjs')])
  const linked = `
    const errors = (() => { const module = {}; ${error}\nreturn module.exports })();
    const linked = (() => { const module = {}; const require = () => errors;
        ${state}\nreturn module.exports })();
  `
  if (agent === 'dsh') {
    const renderer = await asset('dsh-renderer.js')
    return {
      install: `(() => { ${linked}\n${renderer}\n
        installDshBridge(() => undefined, linked.createLinkedState);
      })()`,
      snapshot: 'window.__closureDsh?.update({theme:false,linked:true}) ?? null',
      dispose: 'window.__closureDsh?.update({theme:false,linked:false})',
    }
  }
  const [tasks, quota] = await Promise.all([asset('antigravity-tasks.js'), asset('antigravity-quota.js')])
  return {
    snapshot: `window.__closureAntigravityTasks?.snapshot() ?? (() => {
      ${linked}\n${tasks}\nreturn installAntigravityTasks(linked.createLinkedState);
    })()`,
    dispose: 'window.__closureAntigravityTasks?.dispose()',
    quota,
  }
}

function isClientPage(target) {
  if (target.type !== 'page') return false
  try {
    const url = new URL(target.url)
    if (url.username || url.password) return false
    return agent === 'dsh' ? url.protocol === 'dsh-app:' && url.hostname === 'app'
      : ['http:', 'https:'].includes(url.protocol) && url.hostname === '127.0.0.1' && Boolean(url.port)
  } catch {
    return false
  }
}

async function readLease(file) {
  try {
    const age = Date.now() - (await fs.stat(file)).mtimeMs
    return age >= -5000 && age < 15000
  } catch { return false }
}

async function run() {
  if (!names.has(agent) || !path.isAbsolute(executable ?? '') || !path.isAbsolute(integrationDirectory ?? '')) {
    throw new Error('Invalid integration configuration')
  }
  await fs.mkdir(integrationDirectory, { recursive: true, mode: 0o700 })
  const snapshotFile = path.join(integrationDirectory, agent + '.json')
  const lease = path.join(integrationDirectory, agent + '.lease')
  const sources = await buildSources()

  const env = { ...process.env }
  delete env.ELECTRON_RUN_AS_NODE
  delete env.NODE_OPTIONS
  const app = spawn(executable, ['--remote-debugging-pipe'], {
    env, stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'],
  })
  let alive = true
  app.on('exit', () => { alive = false })
  app.on('error', () => { alive = false })
  const pipe = new DebuggerPipe(app.stdio[4], app.stdio[3])

  async function publish(status, result = {}) {
    const temp = path.join(integrationDirectory, '.' + agent + '-' + instance)
    await fs.writeFile(temp, JSON.stringify({
      ...result, instance, status, pid: app.pid, updatedAt: Date.now(),
    }), { mode: 0o600 })
    await fs.rename(temp, snapshotFile)
  }

  const startedAt = Date.now()
  let connectedPage, quota, quotaDue = 0, wasWatching = false, reloaded = false
  async function detach() {
    const page = connectedPage
    connectedPage = undefined
    quota = undefined
    quotaDue = 0
    if (!page) return
    if (wasWatching) await pipe.evaluate(page.session, sources.dispose).catch(() => {})
    await pipe.send('Target.detachFromTarget', { sessionId: page.session }).catch(() => {})
  }

  try {
    while (alive && !pipe.closed) {
      const watching = await readLease(lease)
      try {
        if (!watching) {
          if (connectedPage && wasWatching) {
            await pipe.evaluate(connectedPage.session, sources.dispose).catch(() => {})
          }
          quota = undefined
          quotaDue = 0
          wasWatching = false
          await publish('paused')
        } else {
          const { targetInfos } = await pipe.send('Target.getTargets')
          const pages = targetInfos.filter(isClientPage)
          if (connectedPage && !pages.some(page => page.targetId === connectedPage.id)) await detach()
          for (const candidate of connectedPage ? [] : pages) {
            const { sessionId: session } = await pipe.send('Target.attachToTarget', { targetId: candidate.targetId, flatten: true })
            if (agent === 'antigravity' && !await pipe.evaluate(session,
              'window === window.top && Boolean(document.querySelector(".agy-shell, .agy-inset-shell"))').catch(() => false)) {
              await pipe.send('Target.detachFromTarget', { sessionId: session }).catch(() => {})
              continue
            }
            connectedPage = { id: candidate.targetId, session, attachedAt: Date.now() }
            if (sources.install) {
              await pipe.send('Page.addScriptToEvaluateOnNewDocument', {
                source: sources.install, runImmediately: true,
              }, session)
            }
            break
          }

          const page = connectedPage
          if (!page) await publish('waiting')
          else {
            const current = await pipe.evaluate(page.session, sources.snapshot)
            wasWatching = true
            if (agent === 'dsh') {
              // DSH registers the account module on navigation. Reload only a page
              // from this helper's fresh launch, never an externally opened client.
              if (!current?.ready && current?.booted && !reloaded &&
                  Date.now() - page.attachedAt > 1800 && Date.now() - startedAt < 15000) {
                reloaded = true
                await pipe.send('Page.reload', {}, page.session)
              }
              const balance = current?.balance
              const account = balance ? {
                accountStatus: balance.status, wallets: balance.wallets, bonusWallets: balance.bonusWallets,
              } : undefined
              await publish(current?.ready ? 'connected' : 'waiting', {
                conversations: current?.state?.conversations, account, renderer: current?.instance,
              })
            } else {
              if (Date.now() > quotaDue) {
                quota = await pipe.evaluate(page.session, sources.quota).catch(() => null)
                quotaDue = Date.now() + (quota?.accountStatus === 'ready' ? 60000 : 5000)
              }
              await publish(current?.instance || quota?.accountStatus === 'ready' ? 'connected' : 'waiting', {
                conversations: current?.conversations, account: quota, renderer: current?.instance,
              })
            }
          }
        }
      } catch {
        await detach()
        await publish('waiting').catch(() => {})
      }
      await sleep(watching ? 750 : 1500)
    }
  } finally {
    await publish('disconnected').catch(() => {})
    // Some Electron builds keep their UI alive after losing the transport.
    // Do not stop the application when the integration fails.
  }
}

if (require.main === module) run().catch(error => {
  console.error(error.message)
  process.exitCode = 1
})
module.exports = { DebuggerPipe }
