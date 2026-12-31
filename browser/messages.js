// Optional app events alongside the runner's ordinary control input.
import { pointers } from './pointers.js'

const encoder = new TextEncoder(), decoder = new TextDecoder()
export function connect(page, handle, { keep, contacts = false, request } = {}) {
  const { wasm, canvas, signal, wake } = page
  // A trapped export retires the instance. Even blood_free would trap again.
  function put(bytes, use) {
    if (signal.aborted) return
    try {
      const length = Math.max(bytes.length, 1), at = wasm.blood_alloc(length, 16) >>> 0
      new Uint8Array(wasm.memory.buffer, at, bytes.length).set(bytes)
      const result = use(at)
      if (!signal.aborted) wasm.blood_free(at, length)
      return result
    } catch (error) { page.fail(error); throw error }
  }
  function tell(kind, mods = 0, a = 0, b = 0, c = 0, d = 0, text = '') {
    const bytes = encoder.encode(text)
    return put(bytes, at => wasm.nako_event(handle, kind, mods, a, b, c, d, at, bytes.length))
  }
  const wear = name => { document.documentElement.dataset.theme = name; document.documentElement.style.colorScheme = name }
  let focus
  function readAsks() {
    try {
      const length = wasm.nako_asks(handle, 0, 0) >>> 0
      if (!length) return
      const at = wasm.blood_alloc(length, 16) >>> 0
      wasm.nako_asks(handle, at, length)
      const data = decoder.decode(new Uint8Array(wasm.memory.buffer, at, length))
      wasm.blood_free(at, length)
      return data
    } catch (error) { page.fail(error); throw error }
  }
  function serve() {
    if (signal.aborted) return
    const data = readAsks()
    if (data) {
      for (const ask of JSON.parse(data)) {
        const { kind, at: where, body } = ask
        if (kind === 'cursor') canvas.style.cursor = where
        else if (kind === 'say') document.querySelector('[aria-live="polite"]').textContent = body
        else if (kind === 'blur') { focus = null; document.activeElement?.blur() }
        else if (kind === 'focus') focus = where
        else if (kind === 'theme' && keep) { wear(where); try { localStorage.setItem(`${keep}-theme`, where) } catch {} }
        else if (kind === 'remember' && keep) { try { localStorage.setItem(`${keep}-view`, body) } catch {} }
        else if (kind === 'copy') copied = body
        else request?.(ask)
      }
    }
    if (focus) {
      const field = [...document.querySelectorAll('input')].find(one => one.ariaLabel === focus)
      if (field) { field.focus({ preventScroll: true }); focus = null }
    }
  }
  function done() { serve(); wake() }
  function size() { tell(13, matchMedia('(pointer: coarse)').matches ? 1 : 0, innerWidth, innerHeight) }
  let copied
  window.addEventListener('copy', e => {
    if (e.target instanceof HTMLInputElement || !e.clipboardData) return
    copied = undefined
    if (!tell(6)) return
    done()
    if (copied === undefined) return
    e.clipboardData.setData('text/plain', copied)
    e.preventDefault()
  }, { capture: true, signal })
  window.addEventListener('resize', () => { size(); done() }, { signal })
  size()
  if (keep) {
    let theme, view
    try { theme = localStorage.getItem(`${keep}-theme`); view = localStorage.getItem(`${keep}-view`) } catch {}
    if (theme) { wear(theme); tell(20, 0, theme === 'dark' ? 1 : 0) }
    if (view) tell(21, 0, 0, 0, 0, 0, view)
  }
  pointers(canvas, tell, done, signal, contacts)
  return { tell, serve, done, put }
}
