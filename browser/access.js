import { A11Y as A, A11Y_ACT as ACT, A11Y_FLAG as FLAG, ROLE, STRIDE } from './abi.js'

// The kit sends a delta of parent-relative semantic nodes. Canvas remains the hit target.
const roles = ['group', 'grid', 'group', 'list', 'listitem', 'heading', null, 'button', 'textbox', 'switch', 'dialog', 'group']
function attr(el, name, value) {
  if (value == null) el.removeAttribute(name)
  else el.setAttribute(name, String(value))
}
export function createAccess(canvas, typed, view, words, action, signal) {
  const root = document.createElement('div'), nodes = new Map(), live = []
  root.style.cssText = 'position:fixed;inset:0;overflow:hidden;opacity:0;pointer-events:none'
  canvas.after(root)
  for (const priority of ['assertive', 'polite']) {
    const region = document.createElement('div')
    region.setAttribute('aria-live', priority)
    root.append(region); live.push(region)
  }
  let syncing = false
  signal.addEventListener('abort', () => { root.remove(); nodes.clear() }, { once: true })
  function make(id, role) {
    const field = role === ROLE.textField, button = role === ROLE.button || role === ROLE.switch
    const el = document.createElement(field ? 'input' : button ? 'button' : 'div')
    el.style.cssText = 'position:absolute;pointer-events:none;box-sizing:border-box;border:0;padding:0;margin:0;font-size:16px'
    if (field) { el.autocomplete = 'off'; el.spellcheck = false; el.autocapitalize = 'off' }
    if (button) {
      el.type = 'button'
      el.onclick = () => action(ACT.press, id)
    }
    if (field || button) el.onfocus = () => { if (!syncing) action(ACT.focus, id) }
    if (role === ROLE.heading) el.setAttribute('aria-level', '2')
    if (roles[role] && role !== ROLE.group) el.setAttribute('role', roles[role])
    return el
  }
  function update(h, p, count, removed, gone, bytes, size, focus, changed) {
    const v = view(), pending = []
    const idAt = at => v.getBigUint64(at, true)
    for (let i = 0; i < gone; i++) {
      const id = idAt((removed >>> 0) + i * 8)
      nodes.get(id)?.el.remove(); nodes.delete(id)
    }
    for (let i = 0; i < count; i++) {
      const at = (p >>> 0) + i * STRIDE.control
      const u = o => v.getUint32(at + o, true), f = o => v.getFloat32(at + o, true)
      const read = o => u(o) + u(o + 4) <= size ? words((bytes >>> 0) + u(o), u(o + 4)) : ''
      const id = idAt(at), parent = idAt(at + A.parent), role = v.getUint8(at + A.role), flags = v.getUint8(at + A.flags)
      const label = read(A.labelAt), value = read(A.valueAt)
      let node = nodes.get(id)
      if (node?.role !== role) {
        const el = make(id, role)
        if (node) { el.append(...node.el.children); node.el.replaceWith(el) }
        node = { el, role }; nodes.set(id, node)
      }
      const { el } = node
      Object.assign(el.style, { left: `${f(A.x)}px`, top: `${f(A.y)}px`, width: `${f(A.w)}px`, height: `${f(A.h)}px` })
      attr(el, 'aria-label', label || null)
      if (role === ROLE.label) el.textContent = label
      if (role === ROLE.textField) {
        if (el.value !== value) el.value = value
        el.readOnly = !!(flags & FLAG.readOnly)
        // Its value is dots. The type tells the browser and screen readers it is a password.
        el.type = flags & FLAG.secret ? 'password' : 'text'
      }
      const mixed = role === ROLE.switch && value === 'mixed'
      if (role === ROLE.switch) {
        attr(el, 'role', mixed ? 'checkbox' : 'switch')
        attr(el, 'aria-checked', mixed ? 'mixed' : !!(flags & FLAG.checked))
      }
      if (role === ROLE.button) {
        attr(el, 'aria-pressed', flags & FLAG.selectable ? !!(flags & FLAG.selected) : null)
        attr(el, 'aria-expanded', flags & FLAG.expanded ? true : null)
      }
      if (role === ROLE.listItem) {
        attr(el, 'aria-posinset', u(A.posInSet) || null); attr(el, 'aria-setsize', u(A.setSize) || null)
      }
      if ('disabled' in el) el.disabled = !!(flags & FLAG.disabled)
      attr(el, 'aria-description', role !== ROLE.textField && !mixed && value && value !== label ? value : null)
      pending.push([el, parent])
    }
    for (const [el, parent] of pending) {
      const container = nodes.get(parent)?.el ?? root
      if (el.parentNode !== container) container.append(el)
    }
    if (changed && owns(document.activeElement)) {
      const next = nodes.get(BigInt.asUintN(64, focus))?.el
      syncing = true
      try {
        if (next) next.focus({ preventScroll: true })
        else if (root.contains(document.activeElement)) typed.focus({ preventScroll: true })
      } finally { syncing = false }
    }
    return 1n
  }
  const owns = el => el === typed || el === canvas || el === document.body || root.contains(el)
  return {
    root, owns,
    imports: {
      blood_ui_capabilities: () => 8192n, // CAP_A11Y
      blood_ui_a11y_update: update,
      blood_ui_a11y_announce(h, p, n, polite) {
        live[polite ? 1 : 0].replaceChildren(words(p, n)); return 1n
      },
    },
  }
}
