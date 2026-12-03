'use strict'

const assert = require('node:assert/strict')
const fs = require('node:fs/promises')
const os = require('node:os')
const path = require('node:path')
const { spawn } = require('node:child_process')
const { setTimeout: sleep } = require('node:timers/promises')
const { test } = require('node:test')

const bridge = path.resolve(__dirname, '../dist/Closure Companion.app/Contents/Resources/Links/ExternalAgentBridge.cjs')
const fixture = `
const fs = require('node:fs');
const read = fs.createReadStream(null,{fd:3});
let pending = '';
read.on('data', chunk => {
  pending += chunk;
  let end;
  while ((end = pending.indexOf('\\0')) !== -1) {
    const request = JSON.parse(pending.slice(0,end));
    pending = pending.slice(end+1);
    const dsh = process.env.CLOSURE_TEST_AGENT === 'dsh';
    let result = {};
    if (request.method === 'Target.getTargets') {
      result = {targetInfos:[{targetId:'test',type:'page',
        url:dsh ? 'dsh-app://app/' : 'http://127.0.0.1:40000/'}]};
    } else if (request.method === 'Target.attachToTarget') {
      result = {sessionId:'fixture-session'};
    } else if (request.method === 'Runtime.evaluate') {
      const expression = request.params.expression;
      let value = true;
      if (expression.includes('linked:true')) {
        value = {ready:true,instance:'dsh-renderer',state:{conversations:[{id:'sample'}]},
          balance:{status:'ready',wallets:[{currency:'CNY',balance:'12.5'}]}};
      } else if (expression.includes('retrieveUserQuotaSummary')) {
        value = {accountStatus:'ready',quota:[{minutes:300,remaining:75}]};
      } else if (expression.includes('installAntigravityTasks')) {
        value = {instance:'antigravity-renderer',conversations:[{id:'sample'}]};
      }
      result = {result:{value}};
    }
    const packet = JSON.stringify({id:request.id,result})+'\\0';
    // Write the reply across chunks at an arbitrary byte boundary.
    fs.writeSync(4, Buffer.from(packet.slice(0,9)));
    fs.writeSync(4, Buffer.from(packet.slice(9)));
  }
});
`

for (const agent of ['dsh', 'antigravity']) {
  test(agent + ' connects, reads data, and pauses without closing the client', async () => {
    const folder = await fs.mkdtemp(path.join(os.tmpdir(), 'closure-link-test-'))
    const mock = path.join(folder, 'mock.cjs')
    const lease = path.join(folder, agent + '.lease')
    const state = path.join(folder, agent + '.json')
    let helper
    let client
    async function waitFor(status) {
      for (let tries = 0; tries < 100; tries++) {
        const value = await fs.readFile(state, 'utf8').then(JSON.parse).catch(() => null)
        if (value?.pid) client = value.pid
        if (value?.status === status) return value
        await sleep(70)
      }
      throw new Error('Missing snapshot: ' + status)
    }

    try {
      await fs.writeFile(mock, '#!' + process.execPath + '\n' + fixture, { mode: 0o700 })
      await fs.writeFile(lease, '')
      helper = spawn(process.execPath, [bridge, agent, mock, folder], {
        env: { ...process.env, CLOSURE_TEST_AGENT: agent }, stdio: ['ignore', 'ignore', 'inherit'],
      })
      const connected = await waitFor('connected')
      assert.equal(connected.conversations[0].id, 'sample')
      assert.equal(connected.account.accountStatus, 'ready')
      if (agent === 'dsh') assert.equal(connected.account.wallets[0].balance, '12.5')
      else assert.equal(connected.account.quota[0].remaining, 75)
      await fs.unlink(lease)
      const paused = await waitFor('paused')
      assert.equal(paused.pid, connected.pid)
      assert.equal(paused.account, undefined)
      process.kill(paused.pid, 0)
    } finally {
      if (client) {
        try { process.kill(client, 'SIGTERM') } catch {}
      }
      if (helper && helper.exitCode === null) {
        const exited = new Promise(resolve => helper.once('exit', resolve))
        await Promise.race([exited, sleep(2000).then(() => helper.kill())])
        await exited
      }
      await fs.rm(folder, { recursive: true, force: true })
    }
  })
}
