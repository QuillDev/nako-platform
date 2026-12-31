// Native owns control input. Forward the editor's raw gestures and shortcuts too.
const KIND = { key: 1, wheel: 2, down: 3, move: 4, up: 5, leave: 15 }
export function pointers(canvas, tell, done, signal, contacts) {
  const listen = (type, fn, extra = {}) => window.addEventListener(type, fn, { capture: true, signal, ...extra })
  const mac = /Mac|iPhone|iPad/.test(navigator.platform)
  const mods = v => (v.ctrlKey || v.metaKey ? 1 : 0) | (v.shiftKey ? 2 : 0) | (v.altKey ? 4 : 0) | ((mac ? v.metaKey : v.ctrlKey) ? 8 : 0)
  let lastKey = 0
  listen('keydown', v => {
    if (v.defaultPrevented || v.isComposing) return
    const quick = v.timeStamp - lastKey < 700 ? 1 : 0
    lastKey = v.timeStamp
    const on = v.target instanceof HTMLButtonElement ? v.target.ariaLabel ?? '' : ''
    if (tell(KIND.key, mods(v), v.target instanceof HTMLInputElement ? 1 : 0, quick, 0, 0, `${v.key}\n${on}`)) {
      v.preventDefault(); v.stopImmediatePropagation(); done()
    }
  })
  listen('wheel', v => {
    if (!contacts && (v.ctrlKey || v.metaKey)) return
    const unit = v.deltaMode === 1 ? 24 : v.deltaMode === 2 ? innerHeight : 1
    const [dx, dy] = v.shiftKey && !v.deltaX ? [v.deltaY, 0] : [v.deltaX, v.deltaY]
    if (tell(KIND.wheel, mods(v), v.clientX, v.clientY, dx * unit, dy * unit)) {
      v.preventDefault(); v.stopImmediatePropagation(); done()
    }
  }, { capture: true, passive: false })
  if (contacts) for (const [type, kind] of [['pointerdown', 47], ['pointermove', 48], ['pointerup', 49], ['pointercancel', 49]]) {
    listen(type, e => {
      if (e.isPrimary || e.pointerType !== 'touch') return
      e.stopImmediatePropagation()
      if (tell(kind, e.pointerId, e.clientX, e.clientY)) done()
    })
  }
  // A finger that moves scrolls, and keeps going for a while after it lifts. One that stays is a tap.
  let finger = null, coast = 0
  signal.addEventListener('abort', () => cancelAnimationFrame(coast), { once: true })
  let last = { x: 0, y: 0, time: 0, clicks: 0 }
  listen('pointerdown', v => {
    if (v.target !== canvas || v.button !== 0 || !v.isPrimary) return
    cancelAnimationFrame(coast)
    const isNear = v.timeStamp - last.time < 400 && Math.hypot(v.clientX - last.x, v.clientY - last.y) < 6
    last = { x: v.clientX, y: v.clientY, time: v.timeStamp, clicks: isNear ? last.clicks + 1 : 1 }
    if (v.pointerType === 'touch') finger = { x: v.clientX, y: v.clientY, isMoving: false, vx: 0, vy: 0, time: v.timeStamp, from: { x: v.clientX, y: v.clientY } }
    // Something Blood drags itself, such as a curve, takes the finger.
    const used = tell(KIND.down, mods(v), v.clientX, v.clientY, last.clicks, finger ? 1 : 0)
    if (finger && used === 2) finger = null
    if (used) done()
  })
  listen('pointermove', v => {
    const moved = [mods(v), v.clientX, v.clientY, v.buttons, v.timeStamp]
    if (!finger) {
      const used = tell(KIND.move, ...moved)
      if (used === 2) v.stopImmediatePropagation()
      if (used) done()
      return
    }
    const [dx, dy] = [finger.x - v.clientX, finger.y - v.clientY]
    if (!finger.isMoving && Math.hypot(v.clientX - finger.from.x, v.clientY - finger.from.y) < 8) return
    finger.isMoving = true
    const time = Math.max(1, v.timeStamp - finger.time)
    Object.assign(finger, { x: v.clientX, y: v.clientY, time: v.timeStamp, vx: 0.7 * dx / time + 0.3 * finger.vx, vy: 0.7 * dy / time + 0.3 * finger.vy })
    v.stopImmediatePropagation()
    if (tell(KIND.wheel, 0, finger.from.x, finger.from.y, dx, dy)) done()
  })
  const cancel = v => {
    if (v.type !== 'pointerup') return
    v.stopImmediatePropagation()
    canvas.dispatchEvent(new Event('pointercancel'))
  }
  const lift = v => {
    if (!(v instanceof PointerEvent)) return // Native-only cancellation above.
    const own = finger
    finger = null
    if (own?.isMoving) {
      // The press under the finger was a scroll, so it is called off.
      cancel(v)
      let time = performance.now()
      const step = now => {
        const passed = Math.min(40, now - time)
        time = now
        own.vx *= 0.996 ** passed
        own.vy *= 0.996 ** passed
        if (Math.hypot(own.vx, own.vy) < 0.03) return
        if (tell(KIND.wheel, 0, own.from.x, own.from.y, own.vx * passed, own.vy * passed)) { done(); coast = requestAnimationFrame(step) }
      }
      coast = requestAnimationFrame(step)
      return
    }
    if (v.type === 'pointercancel') {
      if (tell(KIND.leave)) done()
      return
    }
    const used = tell(KIND.up, mods(v), v.clientX, v.clientY, last.clicks, own ? 1 : 0)
    if (used === 2) cancel(v)
    if (used) done()
  }
  listen('pointerup', lift)
  listen('pointercancel', lift)
  document.documentElement.addEventListener('pointerleave', () => { if (tell(KIND.leave)) done() }, { signal })
}
