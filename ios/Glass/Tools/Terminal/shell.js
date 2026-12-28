// The terminal's screen (xterm.js), in a page of its own with no network. The app has the
// keyboard, the scrolling and the fingers; this draws, and says how things are.

import { Terminal } from './xterm.mjs';

const say = (kind, more = {}) => webkit.messageHandlers.glass.postMessage({ kind, ...more });
const mount = document.getElementById('screen');

const term = new Terminal({
  fontFamily: 'ui-monospace, "SF Mono", Menlo, monospace',
  fontSize: 13,
  scrollback: 5000,
  cursorBlink: false,
  cursorInactiveStyle: 'block',
  // Only what the app does moves it.
  scrollOnUserInput: false,
  // Links go nowhere from here.
  linkHandler: { activate() {} },
});
term.open(mount);
// The app types. The page never has the keyboard.
term.textarea.disabled = true;
const page = term.element.querySelector('.xterm-screen');

let cell = { w: 0, h: 0 };
let reading = false;

function measure() {
  const r = page.getBoundingClientRect();
  cell = { w: r.width / term.cols, h: r.height / term.rows };
}

function fit() {
  if (!mount.clientWidth || !mount.clientHeight) return;
  measure();
  if (!cell.w || !cell.h) return;
  const cols = Math.max(2, Math.floor((mount.clientWidth + 0.5) / cell.w));
  const rows = Math.max(1, Math.floor((mount.clientHeight + 0.5) / cell.h));
  if (cols !== term.cols || rows !== term.rows) term.resize(cols, rows);
  measure();
  tell();
}

// How it is, when that changed.
let told = '';
function tell() {
  const b = term.buffer.active;
  const m = term.modes;
  const s = term.getSelectionPosition();
  const now = {
    cols: term.cols, rows: term.rows, w: cell.w, h: cell.h,
    base: b.baseY, top: b.viewportY, x: b.cursorX, y: b.cursorY,
    alternate: b.type === 'alternate',
    arrows: m.applicationCursorKeysMode,
    brackets: m.bracketedPasteMode,
    mouse: m.mouseTrackingMode !== 'none',
    selection: s ? [s.start.x, s.start.y, s.end.x, s.end.y] : [],
  };
  const text = JSON.stringify(now);
  if (text === told) return;
  told = text;
  say('state', now);
}

function visible() {
  const b = term.buffer.active;
  const lines = [];
  for (let i = 0; i < term.rows; i++) lines.push(b.getLine(b.viewportY + i)?.translateToString(true) ?? '');
  return lines.join('\n').trimEnd();
}
let readSoon = 0;
function read() {
  if (!reading || readSoon) return;
  readSoon = setTimeout(() => {
    readSoon = 0;
    say('text', { text: visible() });
  }, 250);
}

term.onWriteParsed(() => { tell(); read(); });
term.onScroll(() => { tell(); read(); });
term.onSelectionChange(tell);
term.onTitleChange((title) => say('title', { title: title.slice(0, 200) }));
term.onBell(() => say('bell'));
// What programs ask the terminal, and clicks they want to hear about.
term.onData((data) => say('data', { data }));
term.onBinary((data) => say('binary', { data: btoa(data) }));

function point(x, y) {
  const b = term.buffer.active;
  return {
    col: Math.max(0, Math.min(term.cols - 1, Math.floor(x / cell.w))),
    row: Math.max(0, Math.min(b.length - 1, Math.floor(y / cell.h) + b.viewportY)),
  };
}

const APART = /[\s()[\]{}<>"'`,;|│]/;

// xterm.js shows no cursor until its page has the keyboard, which it never does here, or a
// program has had the whole screen: so one has, for no time at all.
function cursor() { term.write('\x1b[?47h\x1b[?47l'); }
cursor();

// The characters of a word around a cell, over the lines it wraps across.
function word(at) {
  const b = term.buffer.active;
  const cols = term.cols;
  const char = (i) => {
    const line = b.getLine(Math.floor(i / cols));
    const c = line?.getCell(i % cols);
    // The second half of a wide character belongs to it.
    if (c && c.getWidth() === 0) return 'x';
    return c?.getChars() || ' ';
  };
  const wraps = (row) => b.getLine(row)?.isWrapped;
  let from = at.row * cols + at.col;
  let to = from;
  if (APART.test(char(from))) return [from, from + 1];
  while (from > 0 && (from % cols || wraps(from / cols)) && !APART.test(char(from - 1))) from--;
  while (((to + 1) % cols || wraps((to + 1) / cols)) && !APART.test(char(to + 1))) to++;
  return [from, to + 1];
}

let held = [0, 0]; // what a selection being made started with
function select(from, to) {
  term.select(from % term.cols, Math.floor(from / term.cols), Math.max(1, to - from));
  tell();
}

function mouse(type, x, y, buttons) {
  const r = page.getBoundingClientRect();
  const where = type === 'mousedown' ? page : document;
  where.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window, clientX: r.x + x, clientY: r.y + y, button: 0, buttons, detail: 1 }));
}

window.glass = {
  write(data) {
    return new Promise((done) => term.write(Uint8Array.fromBase64(data), () => done(true)));
  },
  reset() { term.reset(); cursor(); tell(); },
  clear() { term.clear(); tell(); },
  look({ size, theme, contrast }) {
    term.options.fontSize = size;
    term.options.theme = theme;
    term.options.minimumContrastRatio = contrast;
    fit();
  },
  read(on) { reading = on; read(); },
  scrollTo(line) { term.scrollToLine(line); tell(); read(); },
  toEnd() { term.scrollToBottom(); tell(); read(); },
  // Full-screen programs scroll by themselves: told as a mouse's wheel, or arrows.
  wheel(lines, x, y) {
    const r = page.getBoundingClientRect();
    for (let i = 0; i < Math.min(20, Math.abs(lines)); i++) {
      page.dispatchEvent(new WheelEvent('wheel', { bubbles: true, cancelable: true, deltaMode: 1, deltaY: Math.sign(lines), clientX: r.x + x, clientY: r.y + y }));
    }
  },
  click(x, y) {
    mouse('mousedown', x, y, 1);
    mouse('mouseup', x, y, 0);
  },
  // Selecting: what's at a point first (a word, or just the spot), then as far as another.
  selectAt(x, y, whole) {
    const p = point(x, y);
    const at = p.row * term.cols + p.col;
    const blank = !term.buffer.active.getLine(p.row)?.getCell(p.col)?.getChars().trim();
    held = whole && !blank ? word(p) : [at, at];
    if (whole && !blank) select(...held);
    else if (whole) { term.clearSelection(); tell(); }
    return whole && !blank;
  },
  selectTo(x, y) {
    const p = point(x, y);
    const at = p.row * term.cols + p.col;
    select(Math.min(held[0], at), Math.max(held[1], at + 1));
  },
  // One end of the selection is taken hold of: the other stays.
  holdEnd(start) {
    const s = term.getSelectionPosition();
    if (!s) return;
    const at = start ? s.end.y * term.cols + s.end.x : s.start.y * term.cols + s.start.x;
    held = [at, at];
  },
  selectAll() { term.selectAll(); tell(); },
  unselect() { term.clearSelection(); tell(); },
  selected() { return term.getSelection(); },
};

let settling = 0;
new ResizeObserver(() => {
  clearTimeout(settling);
  settling = setTimeout(fit, 30);
}).observe(mount);
fit();
say('ready');
