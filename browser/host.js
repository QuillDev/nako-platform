// The window the kit asks for: one canvas, its input, and the functions in ui/kit/ui/host/abi.blood. The caller adds the ones for drawing.
import { createAccess } from './access.js'
import { createImages } from './images.js'
import { EV } from './abi.js'
const KEYS = { Tab: 9, Enter: 13, Escape: 27, Backspace: 127, ' ': 32, ArrowUp: 0xf700, ArrowDown: 0xf701, ArrowLeft: 0xf702, ArrowRight: 0xf703, Delete: 0xf728, Home: 0xf729, End: 0xf72b, PageUp: 0xf72c, PageDown: 0xf72d }
const MAC = /Mac|iPhone|iPad/.test(navigator.platform), decoder = new TextDecoder(), encoder = new TextEncoder()

export function createHost(canvas, typed, memory, addFiles, wake, flush, signal) {
  const images = createImages(memory, signal)
  const listen = (target, kind, fn, options) => target.addEventListener(kind, fn, { ...options, signal })
  const queue = [], held = { directTouch: false, text: '', files: [], drop: '' }
  let animating = false, missed = false, pinch = 0, wait = 33, over = false, at = [0, 0], ratio = 0
  const size = () => [innerWidth, innerHeight], now = () => BigInt(Math.round(performance.now() * 1e6))
  const push = (kind, mods = 0, a = 0, b = 0) => {
    const last = queue[queue.length - 1]
    if (last && last.kind === kind && last.mods === mods && (kind === EV.move || kind === EV.resize)) queue.pop()
    queue.push({ kind, mods, a: Math.round(a), b: Math.round(b), at: now() }); wake()
  }
  // Control is the main key, or Command on a Mac.
  const mods = e => ((MAC ? e.metaKey : e.ctrlKey) ? 1 : 0) | (e.shiftKey ? 2 : 0) | (e.altKey ? 4 : 0) | ((MAC ? e.ctrlKey : e.metaKey) ? 8 : 0)
  const point = (kind, e, more = 0) => push(kind, mods(e) | more, e.clientX * 16, e.clientY * 16)
  const type = text => { for (const c of text) { const n = c.codePointAt(0); if (n >= 32 && n !== 127) push(EV.text, 0, 0, n) } }
  const view = () => new DataView(memory().buffer), words = (p, n) => decoder.decode(new Uint8Array(memory().buffer, p >>> 0, n >>> 0))
  const access = createAccess(canvas, typed, view, words, (kind, id) => {
    push(EV.a11yAction, kind, Number(id & 0xffffffffn), Number(id >> 32n))
  }, signal)
  const owns = e => !e.defaultPrevented && access.owns(e.target)
  const redraw = () => push(EV.resize, 0, innerWidth * 16, innerHeight * 16)
  function fit() {
    ratio = devicePixelRatio
    canvas.width = Math.max(1, Math.round(innerWidth * devicePixelRatio)); canvas.height = Math.max(1, Math.round(innerHeight * devicePixelRatio))
    redraw()
  }
  listen(window, 'resize', fit)
  listen(document, 'visibilitychange', () => { if (!document.hidden) fit() })
  // A finger presses, then scrolls once it moves. The kit lets a control being dragged keep it.
  const PRECISE = 1 << 22, TOUCH = 1 << 23
  let finger = null, gliding = 0
  const leave = () => push(EV.move, 0, -16, -16)
  const halt = () => { cancelAnimationFrame(gliding); gliding = 0 }
  signal.addEventListener('abort', halt, { once: true })
  function roll(dx, dy, mods) {
    const last = queue[queue.length - 1]
    if (last?.kind !== EV.scroll || last.mods !== mods) return push(EV.scroll, mods, dx * 16, dy * 16)
    last.a += Math.round(dx * 16); last.b += Math.round(dy * 16); wake()
  }
  function glide(vx, vy, from) {
    gliding = requestAnimationFrame(at => {
      const ms = Math.max(0, Math.min(at - from, 50)), slow = Math.exp(-ms / 325)
      roll(vx * ms, vy * ms, PRECISE | TOUCH)
      if (Math.hypot(vx, vy) * slow > 0.02) glide(vx * slow, vy * slow, at)
      else { gliding = 0; leave() }
    })
  }
  function slide(e) {
    const dx = e.clientX - finger.x, dy = e.clientY - finger.y, ms = Math.max(1, e.timeStamp - finger.at)
    if (!finger.moved && Math.hypot(dx, dy) < 8) return
    roll(dx, dy, PRECISE | TOUCH)
    point(EV.move, e)
    finger = { ...finger, moved: true, x: e.clientX, y: e.clientY, at: e.timeStamp, vx: 0.6 * finger.vx + 0.4 * dx / ms, vy: 0.6 * finger.vy + 0.4 * dy / ms }
  }
  // Direct manipulation: a drag follows the finger, a pinch moves its center and rolls a Control-wheel there.
  const touches = new Map()
  const gripped = e => held.grip?.[1] > 0 && e.clientY >= held.grip[0] && e.clientY <= held.grip[1]
  function direct(e) {
    if (e.pointerType !== 'touch') return false
    const down = e.type === 'pointerdown'
    if (!touches.size && !(down && (held.directTouch || gripped(e)) && !finger)) return false
    const span = () => {
      const [a, b] = touches.values()
      return Math.max(1, Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY))
    }
    if (down) {
      e.preventDefault(); halt(); canvas.setPointerCapture(e.pointerId)
      touches.set(e.pointerId, e)
      if (touches.size === 1) { point(EV.move, e); point(EV.down, e); return true }
    } else if (!touches.has(e.pointerId)) return true
    else if (e.type === 'pointercancel') { touches.clear(); push(EV.blur); return true }
    else if (e.type === 'pointerup') {
      touches.delete(e.pointerId)
      if (!touches.size) { point(EV.up, e); return true }
    } else {
      const before = touches.size === 2 ? span() : 0
      touches.set(e.pointerId, e)
      if (!before) { if (touches.size === 1) point(EV.move, e); return true }
      const [a, b] = touches.values()
      push(EV.move, 0, (a.clientX + b.clientX) * 8, (a.clientY + b.clientY) * 8)
      push(EV.scroll, PRECISE | 1, 0, 1600 * Math.log(span() / before))
      return true
    }
    // Re-anchor the drag without clicking when the finger count changes.
    push(EV.blur)
    const [a, b = a] = touches.values()
    push(EV.down, 1, (a.clientX + b.clientX) * 8, (a.clientY + b.clientY) * 8)
    return true
  }
  listen(canvas, 'pointermove', e => { if (direct(e)) return; if (e.pointerType !== 'touch') point(EV.move, e); else if (finger?.id === e.pointerId) slide(e) })
  // Lifting a finger also leaves. A glide still needs to know which part it moves.
  listen(canvas, 'pointerleave', () => { if (!gliding && !touches.size) leave() })
  listen(canvas, 'pointerdown', e => {
    if (direct(e)) return
    e.preventDefault()
    const touch = e.pointerType === 'touch'
    if (touch && finger) return
    if (!touch && !access.root.contains(document.activeElement)) typed.focus({ preventScroll: true })
    canvas.setPointerCapture(e.pointerId)
    // Touching a page that still glides only stops it.
    const still = !gliding
    halt()
    if (touch) { finger = { id: e.pointerId, x: e.clientX, y: e.clientY, at: e.timeStamp, vx: 0, vy: 0, moved: false }; point(EV.move, e) }
    if (still) point(EV.down, e, [0, 2, 1][e.button] << 16)
  })
  listen(canvas, 'pointercancel', e => { if (direct(e)) return; finger = null; push(EV.blur) })
  listen(canvas, 'pointerup', e => {
    if (direct(e)) return
    const touch = e.pointerType === 'touch', was = finger
    if (touch && was?.id !== e.pointerId) return
    point(EV.up, e, [0, 2, 1][e.button] << 16)
    if (!touch) return
    finger = null
    if (was.moved && e.timeStamp - was.at < 60) glide(was.vx, was.vy, performance.now())
    // Mobile browsers require focus within the tap to open the keyboard.
    flush(true)
  })
  listen(canvas, 'contextmenu', e => e.preventDefault())
  // Browsers send a trackpad pinch as a wheel with Control held.
  listen(canvas, 'wheel', e => { e.preventDefault(); if (e.ctrlKey) { pinch -= e.deltaY * [1, 16, innerHeight][e.deltaMode] * 0.01; at = [e.clientX, e.clientY]; return wake() } push(EV.scroll, e.deltaMode || (e.wheelDeltaY && e.wheelDeltaY % 120 === 0) ? 0 : PRECISE, -e.deltaX * [1, 40, innerWidth * 0.875][e.deltaMode] * 16, -e.deltaY * [1, 40, innerHeight * 0.875][e.deltaMode] * 16) }, { passive: false })
  listen(window, 'focus', () => push(EV.focus))
  listen(window, 'blur', () => push(EV.blur))
  listen(window, 'keydown', e => {
    if (!owns(e) || e.isComposing || ['Process', 'Dead', 'Unidentified'].includes(e.key)) return
    const m = mods(e), chord = m & 9, key = e.key.toLowerCase()
    // These stay the browser's: reload, its own tools, the address bar, tabs, zoom and full screen.
    if (/^F\d+$/.test(e.key) || (chord && (/^[rltw+=\-0]$/.test(key) || (e.shiftKey && /^[ijcn]$/.test(key))))) return
    // Let the browser open its trusted clipboard event, including menu actions.
    if ((m & 1) && !(m & 12) && /^[cxv]$/.test(key)) return
    const more = m | (e.repeat ? 16 : 0)
    if (KEYS[e.key]) push(EV.key, more, KEYS[e.key])
    else if ([...e.key].length !== 1) return void push(EV.mods, m)
    // AltGr reads as Control and Alt, but types.
    else if (chord && !e.getModifierState('AltGraph')) push(EV.key, more, key.codePointAt(0))
    else type(e.key)
    e.preventDefault()
  })
  listen(window, 'keyup', e => {
    if (!owns(e)) return
    const code = KEYS[e.key] ?? ([...e.key].length === 1 ? e.key.toLowerCase().codePointAt(0) : 0)
    if (code) push(EV.keyUp, mods(e), code)
    push(EV.mods, mods(e))
  })
  // On-screen keyboards often send only beforeinput, with no useful keydown.
  for (const el of [typed, access.root]) {
    listen(el, 'beforeinput', e => {
      if (e.isComposing || e.defaultPrevented) return
      const key = { deleteContentBackward: 127, deleteContentForward: KEYS.Delete, insertLineBreak: 13, insertParagraph: 13 }[e.inputType]
      if (key) { e.preventDefault(); push(EV.key, 0, key) }
    })
    listen(el, 'input', e => {
      if (e.isComposing || e.inputType === 'insertFromComposition') return
      type(e.data ?? (el === typed ? typed.value : ''))
      if (el === typed) typed.value = ''
    })
    listen(el, 'compositionend', e => { type(e.data || ''); if (el === typed) typed.value = '' })
  }
  let copying = null
  for (const kind of ['copy', 'cut']) listen(window, kind, e => {
    if (!owns(e) || !e.clipboardData) return
    e.preventDefault()
    flush()
    copying = e.clipboardData
    try { push(EV.key, 1, kind === 'copy' ? 99 : 120); flush() }
    finally { copying = null }
  })
  listen(window, 'paste', async e => {
    if (!owns(e) || !e.clipboardData) return
    e.preventDefault()
    const text = e.clipboardData.getData('text/plain'), files = [...e.clipboardData.files]
    const paths = files.length ? await addFiles(files) : []
    if (signal.aborted) return
    flush()
    held.text = text; held.files = paths
    push(EV.key, 1, 118); flush()
  })
  const drag = e => { if (e.dataTransfer?.types.includes('Files')) { e.preventDefault(); over = true; at = [e.clientX, e.clientY]; wake() } }
  listen(window, 'dragenter', drag); listen(window, 'dragover', drag)
  listen(window, 'dragleave', e => { if (!e.relatedTarget) { over = false; wake() } })
  listen(window, 'drop', async e => {
    e.preventDefault(); over = false; at = [e.clientX, e.clientY]
    held.drop = (await addFiles([...e.dataTransfer.files])).map(p => `file://${encodeURI(p).replace(/[#?]/g, encodeURIComponent)}`).join('\n'); wake()
  })
  fit(); if (document.hasFocus()) push(EV.focus)
  if (document.activeElement === document.body && !matchMedia('(pointer: coarse)').matches) typed.focus({ preventScroll: true })

  const fill = (text, p, n) => { const b = encoder.encode(text); if (n >>> 0 >= b.length) new Uint8Array(memory().buffer, p >>> 0, b.length).set(b); return BigInt(b.length) }
  const floats = (p, all) => all.forEach((v, i) => view().setFloat32((p >>> 0) + i * 4, v, true))
  function poll(host, ms, p, cap) {
    // A window can move to a screen of another scale without a resize.
    if (ratio !== devicePixelRatio) fit()
    if (!queue.length && animating) queue.push({ kind: EV.tick, mods: 0, a: 0, b: 0, at: now() })
    const some = queue.splice(0, cap >>> 0), v = view()
    // The runner draws before polling. Give input one more turn to reach the screen.
    wait = some.length ? 0 : Number(ms)
    some.forEach((e, i) => { const o = (p >>> 0) + i * 24; v.setUint32(o, e.kind, true); v.setUint32(o + 4, e.mods, true); v.setInt32(o + 8, e.a, true); v.setInt32(o + 12, e.b, true); v.setBigUint64(o + 16, e.at, true) })
    return BigInt(some.length)
  }
  // Calls `show(width, height, ratio, ready)` when a frame can be seen. It says whether it took the frame, and calls
  // `ready` when it can take another.
  function present(flags, show) {
    animating = (flags & 1n) !== 0n
    const [w, t] = size()
    // 0 tells the app that nobody can see it.
    if (!w || !t || document.hidden) return 0n
    const took = show(w, t, devicePixelRatio, () => {
      // The kit forgets a frame that wasn't taken, so ask it for a new one.
      if (missed) { missed = false; redraw() } else if (animating) wake()
    })
    if (!took) missed = true
    return 1n
  }
  return {
    held, redraw, present, words, floats, clearImages: images.clear, releaseImage: images.release,
    get pending() { return queue.length > 0 },
    get busy() { return animating || queue.length > 0 },
    get wait() { return wait },
    imports: {
      ...access.imports, ...images.imports,
      blood_ui_ui_scale: () => 1, blood_ui_launch_prev_pid: () => 0, blood_ui_now_ns: now, blood_ui_open: () => 1n, blood_ui_adopt: h => h, blood_ui_set_visible: () => 1n,
      blood_ui_set_title: () => 1n, blood_ui_set_theme: () => 1n, blood_ui_set_logical_size() {}, blood_ui_wait() {},
      blood_ui_poll: poll, blood_ui_poll_live: poll,
      blood_ui_set_cursor(h, kind) { canvas.style.cursor = ['', 'pointer', 'text', 'ew-resize', 'ns-resize'][kind] ?? ''; return 1n },
      blood_ui_toggle_fullscreen: () => { document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen(); return 1n },
      blood_ui_window_state: () => document.fullscreenElement ? 2n : 0n,
      blood_ui_window_display(h, p) { const [w, t] = size(); floats(p, [0, 0, w, t, 0, 0, w, t, 0, 0, 0, 0, 0, 0, devicePixelRatio]); view().setUint32((p >>> 0) + 60, 0, true); return 1n },
      blood_ui_clipboard_read: (h, p, n) => fill(held.text, p, n),
      blood_ui_clipboard_write(h, p, n) {
        const text = words(p, n)
        if (copying) copying.setData('text/plain', text)
        else if (navigator.clipboard?.writeText) navigator.clipboard.writeText(text).catch(() => {})
        else return 0n
        held.text = text
        return 1n
      },
      blood_ui_drop_point: (h, p) => { floats(p, at); return over ? 1n : 0n },
      blood_ui_pinch(h, p) { if (!pinch) return 0n; floats(p, [Math.exp(Math.max(-1, Math.min(1, pinch))), ...at]); pinch = 0; return 1n },
      blood_ui_drop_read: (h, p, n) => { const size = fill(held.drop, p, n); if (n && size) held.drop = ''; return size },
    },
  }
}
