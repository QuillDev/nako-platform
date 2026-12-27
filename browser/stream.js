// Streaming video for a page: a <video> behind the window, and hls.js where the browser needs it.
// The app supplies addresses through `resolve`, so sessions and sign-in stay in the app.

const EXPIRED = new Set([404, 410])

function kindOf(Hls, data) {
  if (EXPIRED.has(data.response?.code) && [Hls.ErrorDetails.FRAG_LOAD_ERROR, Hls.ErrorDetails.LEVEL_LOAD_ERROR].includes(data.details)) return 'expired'
  return data.type === Hls.ErrorTypes.MEDIA_ERROR ? 'media' : 'network'
}

function covers(ranges, time) {
  for (let i = 0; i < ranges.length; i++) if (time >= ranges.start(i) - 0.05 && time <= ranges.end(i) + 0.05) return true
  return false
}

function cueText(track) {
  return [...track.activeCues ?? []].map(cue => cue.getCueAsHTML?.().textContent ?? '').join('\n')
}

class Player {
  constructor(open, options, emit) {
    this.id = open.id
    this.state = { ...open }
    this.options = options
    this.emit = status => queueMicrotask(() => emit({ id: this.id, ...status }))
    this.attempts = 0
    this.run = null
  }

  start() {
    this.stop()
    const video = document.createElement('video')
    Object.assign(video, { playsInline: true, crossOrigin: 'anonymous', preload: 'auto', volume: this.state.volume, muted: this.state.volume === 0, defaultPlaybackRate: this.state.rate })
    this.options.surface.prepend(video)
    const run = { video, off: new AbortController(), offset: 0, found: null, hls: null, track: null, styled: null, native: false }
    this.run = run
    this.listen(run)
    this.emit({ buffering: true, playing: this.state.playing, ended: false, error: '', caption: '', fullscreen: document.fullscreenElement !== null })
    this.attach(run).catch(error => this.failed(run, { kind: 'network', error }))
  }

  async attach(run) {
    const { source, position } = this.state
    const found = await this.options.resolve({ source, position, signal: run.off.signal })
    if (this.run !== run) { found.release?.(); return }
    run.found = found
    run.offset = found.offset ?? 0
    if (!found.hls) { run.video.src = found.url; return }
    const Hls = await this.options.hls?.()
    if (this.run !== run) return
    if (Hls?.isSupported()) this.attachHls(run, Hls)
    else if (run.video.canPlayType('application/vnd.apple.mpegurl')) { run.idleMs = found.idleMs ?? null; run.video.src = found.url }
    else this.failed(run, { kind: 'unsupported' })
  }

  attachHls(run, Hls) {
    const at = Math.max(0, this.state.position - run.offset)
    const hls = new Hls({ autoStartLoad: false, maxBufferLength: 30, maxMaxBufferLength: 30, startPosition: at, ...run.found.config?.(Hls) })
    run.hls = hls
    let recovered = false
    hls.on(Hls.Events.LEVEL_LOADED, (_event, data) => {
      // A finished playlist can be read far ahead. One still being made can't.
      if (!data.details.live) Object.assign(hls.config, { maxBufferLength: 600, maxMaxBufferLength: 600, maxBufferSize: 120_000_000, backBufferLength: 60 })
    })
    hls.on(Hls.Events.MANIFEST_PARSED, () => hls.startLoad(Math.max(0, this.state.position - run.offset)))
    hls.on(Hls.Events.ERROR, (_event, data) => {
      const kind = kindOf(Hls, data)
      if (!data.fatal && kind !== 'expired') return
      if (kind === 'media' && !recovered) { recovered = true; hls.recoverMediaError(); return }
      hls.stopLoad()
      this.failed(run, { kind, status: data.response?.code, error: data.error })
    })
    hls.loadSource(run.found.url)
    hls.attachMedia(run.video)
  }

  // The app may change its mind about the address and ask for another go.
  failed(run, problem) {
    if (this.run !== run) return
    const verdict = this.options.recover?.({ ...problem, source: this.state.source, found: run.found, attempts: this.attempts })
    if (verdict === true) { this.attempts++; this.start(); return }
    this.stop()
    this.state.playing = false
    this.emit({ error: typeof verdict === 'string' ? verdict : 'Could not play this video.', buffering: false, playing: false })
  }

  listen(run) {
    const { video } = run
    const on = (target, names, act) => { for (const name of names.split(' ')) target.addEventListener(name, act, { signal: run.off.signal }) }
    let last = 0
    const report = () => {
      if (video.readyState < HTMLMediaElement.HAVE_METADATA) return
      last = performance.now()
      this.state.position = video.currentTime + run.offset
      const duration = video.duration + run.offset
      this.emit({
        position: this.state.position, playing: !video.paused, ended: video.ended,
        buffering: video.seeking || (!video.paused && video.readyState < HTMLMediaElement.HAVE_FUTURE_DATA),
        ...(Number.isFinite(duration) && duration > 0 ? { duration } : {}),
      })
    }
    on(video, 'loadedmetadata', () => {
      video.currentTime = Math.max(0, this.state.position - run.offset)
      video.playbackRate = this.state.rate
      this.showCaptions(run)
      if (this.state.playing) this.play()
    })
    on(video, 'timeupdate', () => { if (performance.now() - last >= 220) report() })
    on(video, 'playing', () => { this.attempts = 0; this.state.playing = true; report() })
    on(video, 'pause', () => { this.state.playing = false; report() })
    on(video, 'seeked waiting canplay ended', report)
    on(video, 'seeked', () => this.sayCaption(run))
    on(video, 'error', () => this.failed(run, { kind: video.error?.code === MediaError.MEDIA_ERR_NETWORK ? 'network' : 'media', error: video.error }))
    on(video, 'webkitbeginfullscreen webkitendfullscreen', event => {
      run.native = event.type === 'webkitbeginfullscreen'
      this.emit({ fullscreen: run.native })
      this.showCaptions(run)
    })
    on(document, 'fullscreenchange', () => this.emit({ fullscreen: document.fullscreenElement !== null }))
    on(document, 'visibilitychange', () => {
      if (document.hidden) { run.hiddenAt = Date.now(); return }
      if (!this.state.playing) return
      if (this.stale(run)) this.start()
      else { run.hls?.startLoad(-1); this.play() }
    })
  }

  // A browser that plays HLS itself can't renew a session that ran out in the background.
  stale(run) { return run.idleMs != null && run.hiddenAt != null && Date.now() - run.hiddenAt >= run.idleMs }

  async play() {
    this.state.playing = true
    const { run } = this
    if (!run) { this.start(); return }
    if (this.stale(run)) { this.start(); return }
    if (run.video.readyState < HTMLMediaElement.HAVE_METADATA) return
    // A browser may refuse to start sound on its own. Say so instead of showing it as playing.
    try { await run.video.play() } catch { if (this.run === run && run.video.paused) this.pause() }
  }

  pause() { this.state.playing = false; this.run?.video.pause(); this.emit({ playing: false, buffering: false }) }

  seek(position) {
    this.state.position = position
    const { run } = this
    if (!run) return
    const local = position - run.offset
    if (run.found && !run.found.hls) run.video.currentTime = position
    else if (local >= 0 && covers(run.video.seekable, local)) run.video.currentTime = local
    else this.start()
  }

  rate(value) { this.state.rate = value; if (this.run) this.run.video.playbackRate = value }
  volume(value) { this.state.volume = value; if (this.run) Object.assign(this.run.video, { volume: value, muted: value === 0 }) }

  captions(track) { this.state.track = track; if (this.run?.video.readyState >= HTMLMediaElement.HAVE_METADATA) this.showCaptions(this.run) }

  showCaptions(run) {
    if (run.track) { run.track.track.mode = 'disabled'; run.track.remove(); run.track = null; this.emit({ caption: '' }) }
    run.styled?.abort()
    run.styled = null
    const { track, source } = this.state
    if (track == null) return
    // The system's own full screen covers anything the app draws.
    if (!this.options.styled || run.native) { this.showPlain(run, track); return }
    const styled = new AbortController()
    run.styled = styled
    this.options.styled({ source, track, offset: run.offset, video: run.video, signal: styled.signal }).catch(() => false).then(drawn => {
      if (!drawn && !styled.signal.aborted) this.showPlain(run, track)
    })
  }

  showPlain(run, track) {
    const { source } = this.state
    const element = document.createElement('track')
    element.kind = 'captions'
    element.src = this.options.captions?.({ source, track, offset: run.offset }) ?? track
    run.video.append(element)
    run.track = element
    element.track.addEventListener('cuechange', () => this.sayCaption(run), { signal: run.off.signal })
    this.sayCaption(run)
  }

  sayCaption(run) {
    if (!run.track) return
    // The app draws the words, except where the system's own full screen covers it.
    run.track.track.mode = run.native ? 'showing' : 'hidden'
    this.emit({ caption: run.native ? '' : cueText(run.track.track) })
  }

  async fullscreen() {
    try {
      if (document.fullscreenElement) await document.exitFullscreen()
      else if (document.fullscreenEnabled) await document.documentElement.requestFullscreen()
      else this.run?.video.webkitEnterFullscreen?.()
    } catch { this.emit({ fullscreen: false }) }
  }

  stop() {
    const { run } = this
    this.run = null
    if (!run) return
    run.off.abort()
    run.styled?.abort()
    run.hls?.destroy()
    run.found?.release?.()
    run.video.pause(); run.video.removeAttribute('src'); run.video.load(); run.video.remove()
  }
}

/**
 * Plays one stream at a time behind the window. Returns what takes an order as JSON.
 *
 * - `resolve({ source, position, signal })` gives `{ url, hls, offset, config, idleMs, release }`.
 *   `offset` is where the stream starts in the whole video. `config(Hls)` adds hls.js settings, such as loaders.
 * - `hls()` loads hls.js. Without it only browsers that play HLS themselves can.
 * - `captions({ source, track, offset })` gives a WebVTT address.
 * - `styled({ source, track, offset, video, signal })` draws captions over the video itself until `signal` aborts.
 *   It resolves to false when it can't, and the plain ones are shown instead.
 * - `recover(problem)` returns true to start over, or the words to show.
 */
export function streamHost({ event, resolve, hls, captions, styled, recover, surface = document.body }) {
  const options = { resolve, hls, captions, styled, recover, surface }
  const emit = status => event(JSON.stringify(status))
  let player = null, current = null
  function replace(id, next) { player?.stop(); current = id; player = next; player?.start() }
  addEventListener('pagehide', () => { if (player) { player.pause(); player.stop() } })
  addEventListener('pageshow', () => { if (player && !player.run) player.start() })
  return json => {
    const order = JSON.parse(json)
    if (order.op === 'open') replace(order.id, new Player(order, options, emit))
    else if (order.op === 'clear') replace(order.id, null)
    else if (order.id !== current) return
    else if (order.op === 'close') { replace(null, null); if (document.fullscreenElement) void document.exitFullscreen() }
    else if (!player) return
    else if (order.op === 'captions') player.captions(order.track)
    else if (['play', 'pause', 'fullscreen'].includes(order.op)) void player[order.op]()
    else if (['seek', 'rate', 'volume'].includes(order.op)) player[order.op](order.value)
  }
}
