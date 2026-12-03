const post = message => window.webkit.messageHandlers.closure.postMessage(message)

function setStorage(key, value) {
  const string = value === null ? null : String(value)
  post({ action: 'storage', key, value: string }).catch(console.error)
}

const values = new Map(Object.entries(window.closureStorage))
Object.defineProperty(window, 'localStorage', {
  value: {
    getItem(key) { return values.get(String(key)) ?? null },
    setItem(key, value) {
      values.set(String(key), String(value))
      setStorage(String(key), value)
    },
    removeItem(key) {
      values.delete(String(key))
      setStorage(String(key), null)
    },
  },
})

let cursorHandler
let pointerAllowed = false
window.closureCursor = (x, y) => {
  cursorHandler?.({ x, y })
  return pointerAllowed
}

window.closureCompanion = {
  onCursor: callback => { cursorHandler = callback },
  setInteractive: value => { pointerAllowed = value },
  getLinkedState: () => post({ action: 'state' }),
  getRuntimeSettings: () => post({ action: 'settings' }),
  setRuntimeSetting: (key, enabled) => updateSettings({ action: 'set', key, enabled }),
  launchAgent: agent => updateSettings({ action: 'launch', agent }),
  quit: () => post({ action: 'quit' }),
}

async function updateSettings(message) {
  const result = await post(message)
  const url = new URL(location.href)
  const linked = String(Boolean(result.codexLinked || result.dshLinked || result.antigravityLinked))
  if (result.ok && url.searchParams.get('codexLinked') !== linked) {
    setTimeout(() => post({ action: 'reload' }).catch(console.error), 0)
  }
  return result
}

const readyTimer = setInterval(() => {
  const pet = window.__dshClosurePet
  if (pet?.phase === 'running' || pet?.phase === 'failed') {
    clearInterval(readyTimer)
    post({ action: 'ready', phase: pet.phase, error: pet.error ?? '' }).catch(console.error)
  }
}, 80)
