// Let the browser animate an image without waking the application for each frame.
export function createImages(memory, signal) {
  const animations = new Map(), buttons = []
  function placeAnimation(id, p, n, x, y, w, h, radius, cx, cy, cw, ch) {
    let slot = animations.get(id)
    if (!slot) {
      slot = { url: URL.createObjectURL(new Blob([new Uint8Array(memory().buffer, p >>> 0, n >>> 0)], { type: 'image/png' })), images: [], visible: 0 }
      animations.set(id, slot)
    }
    // One upload can appear in several places.
    let image = slot.images[slot.visible++]
    if (!image) {
      image = new Image()
      image.alt = ''; image.src = slot.url
      image.style.cssText = 'position:fixed;pointer-events:none;mask-composite:intersect'
      document.body.append(image)
      slot.images.push(image)
    }
    const inset = cw > 0 && ch > 0 ? [cy - y, x + w - cx - cw, y + h - cy - ch, cx - x].map(d => `${Math.max(0, d)}px`).join(' ') : '0px'
    Object.assign(image.style, { left: `${x}px`, top: `${y}px`, width: `${w}px`, height: `${h}px`, clipPath: `inset(${inset} round ${radius}px)` })
    // Leave the canvas controls visible when zooming past them.
    image.style.maskImage = buttons.filter(([a, b, r]) => a + r > x && a - r < x + w && b + r > y && b - r < y + h)
      .map(([a, b, r]) => `radial-gradient(circle at ${a - x}px ${b - y}px, transparent ${r}px, black ${r + 1}px)`).join(',')
  }

  function finishAnimations() {
    for (const [id, slot] of animations) {
      while (slot.images.length > slot.visible) slot.images.pop().remove()
      if (!slot.visible) release(id)
      slot.visible = 0
    }
    buttons.length = 0
  }

  function release(id) {
    const slot = animations.get(id)
    if (!slot) return
    for (const image of slot.images) image.remove()
    URL.revokeObjectURL(slot.url)
    animations.delete(id)
  }

  function clear() {
    for (const id of animations.keys()) release(id)
    buttons.length = 0
  }
  signal.addEventListener('abort', clear, { once: true })
  return {
    clear, release,
    imports: {
      nako_image_place: placeAnimation,
      nako_image_cutout: (x, y, size) => buttons.push([x + size / 2, y + size / 2, size / 2]),
      nako_image_done: finishAnimations,
    },
  }
}
