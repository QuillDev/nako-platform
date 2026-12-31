// Host events and accessibility nodes from the UI kit (LICENSE-blood.txt).
export const STRIDE = Object.freeze({ control: 64 })

export const A11Y = Object.freeze({
  id: 0,
  parent: 8,
  x: 16,
  y: 20,
  w: 24,
  h: 28,
  labelAt: 32,
  labelLen: 36,
  valueAt: 40,
  valueLen: 44,
  posInSet: 48,
  setSize: 52,
  role: 56,
  flags: 57,
  reserved: 58,
  pad: 60,
})

export const ROLE = Object.freeze({
  group: 0,
  grid: 1,
  scrollView: 2,
  list: 3,
  listItem: 4,
  heading: 5,
  label: 6,
  button: 7,
  textField: 8,
  switch: 9,
  dialog: 10,
  embed: 11,
})

export const A11Y_FLAG = Object.freeze({
  checked: 1,
  expanded: 2,
  selected: 4,
  disabled: 8,
  selectable: 16,
  readOnly: 32,
  secret: 64,
})

export const EV = Object.freeze({
  tick: 1,
  resize: 2,
  move: 3,
  down: 4,
  up: 5,
  scroll: 6,
  key: 7,
  text: 8,
  menu: 9,
  quit: 10,
  hotkey: 11,
  blur: 12,
  focus: 13,
  mods: 14,
  preedit: 15,
  commit: 16,
  a11yAction: 17,
  keyUp: 18,
})

export const A11Y_ACT = Object.freeze({
  press: 1,
  focus: 2,
  voice: 3,
})
