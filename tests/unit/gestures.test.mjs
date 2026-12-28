// Fingers on the web viewer as only a trackpad (web/input.js): what a computer is told.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { setMaxListeners } from 'node:events';
import { Gesture, Input, Phase, gestureFields, inputEvent } from '../../web/proto.js';
import { MAC_KEYCODES as K } from '../../web/keymap.js';

const realInterval = globalThis.setInterval;
globalThis.setInterval = (...a) => realInterval(...a).unref(); // log.js flushes on a timer
const win = new EventTarget();
setMaxListeners(0, win);
globalThis.window = win;
globalThis.addEventListener = win.addEventListener.bind(win);
const cursorEl = { classList: { add() {}, remove() {}, toggle() {} }, style: {} };
globalThis.document = Object.assign(new EventTarget(), { getElementById: () => cursorEl });
globalThis.location = { hash: '', href: 'https://x/' };
globalThis.screen = { width: 1, height: 1 };
globalThis.devicePixelRatio = 1;
globalThis.ResizeObserver = class { observe() {} };
globalThis.requestAnimationFrame = (f) => setTimeout(f, 8);
globalThis.cancelAnimationFrame = clearTimeout;
globalThis.fetch = async () => ({});
const { attachInput } = await import('../../web/input.js');

const wait = (ms) => new Promise((ok) => setTimeout(ok, ms));

function setup({ os = 'macos', gestures = os === 'macos', beside = true, trackpad = true } = {}) {
  const canvas = { dataset: { stream: '0' }, setPointerCapture() {}, getBoundingClientRect: () => ({ left: 0, top: 0, width: 400, height: 400 }) };
  const screens = Object.assign(new EventTarget(), { closest: () => canvas, querySelectorAll: () => [canvas], contains: () => true, style: {}, clientWidth: 400, clientHeight: 400 });
  const sent = [];
  const input = attachInput({
    screens, keySink: Object.assign(new EventTarget(), { focus() {}, blur() {} }), control() {}, nextClipboard: async () => ({}),
    onPaste() {}, onLocalShortcut() {}, onZoom() {}, send: (kind, f) => sent.push({ kind, ...f }),
  });
  input.setHostOs(os);
  input.setVideoSize(0, 400, 400);
  input.setTrackpad(trackpad);
  input.setGestures(gestures);
  input.setBeside(beside);
  sent.length = 0;
  const at = [];
  let t = 0;
  const fire = (type, id) => screens.dispatchEvent(Object.assign(new Event(type, { cancelable: true }), { clientX: at[id][0], clientY: at[id][1], pointerId: id + 1, pointerType: 'touch', button: 0 }));
  return {
    input, screens, sent,
    down(...points) { for (const p of points) { at.push(p); fire('pointerdown', at.length - 1); } },
    move(...points) { t++; points.forEach((p, i) => { at[i] = p; fire('pointermove', i); }); },
    up() { at.forEach((_, i) => fire('pointerup', i)); at.length = 0; },
    keys: () => sent.filter((e) => e.kind === Input.KEY_DOWN).map((e) => e.keycode),
    gestures: () => sent.filter((e) => e.kind === Input.GESTURE).map((e) => [e.button, e.keycode]),
    clicks: () => sent.filter((e) => e.kind === Input.DOWN).map((e) => e.button),
  };
}

test('the bytes are the host\'s (glass_proto::InputEvent::Gesture)', () => {
  const b = inputEvent(Input.GESTURE, gestureFields(Gesture.ROTATE, Phase.CHANGED, -1.5));
  assert.deepEqual([...b], [13, 1, 2, 0, 0, 0, 0xc0, 0xbf, 0, 0, 0, 0]);
});

test('three fingers swipe between spaces and windows, once', () => {
  const three = [[100, 200], [140, 200], [180, 200]];
  const by = (dx, dy) => three.map(([x, y]) => [x + dx, y + dy]);
  const swipe = (options, dx, dy) => {
    const f = setup(options);
    f.down(...three);
    f.move(...by(dx / 2, dy / 2));
    f.move(...by(dx, dy));
    f.move(...by(dx * 2, dy * 2));
    f.up();
    assert.deepEqual(f.clicks(), []);
    assert.equal(f.sent.filter((e) => e.kind === Input.KEY_UP).length, f.keys().length, 'nothing stays pressed');
    return f.keys();
  };
  assert.deepEqual(swipe({}, 0, -80), [K.ControlLeft, K.ArrowUp]);
  assert.deepEqual(swipe({}, -80, 0), [K.ControlLeft, K.ArrowRight]);
  assert.deepEqual(swipe({ beside: false }, 80, 0), [K.ControlLeft, K.ArrowLeft]);
  assert.deepEqual(swipe({ trackpad: false, beside: false }, 0, 80), [K.ControlLeft, K.ArrowDown]);
  assert.deepEqual(swipe({ os: 'windows' }, 0, -80), [K.MetaLeft, K.Tab]);
  assert.deepEqual(swipe({ os: 'linux' }, -80, 0), [K.MetaLeft, K.PageDown]);
});

test('a pinch is the Mac\'s when there\'s no picture here, and this view\'s when there is', () => {
  const pinch = (options) => {
    const f = setup(options);
    f.down([180, 200], [220, 200]);
    f.move([150, 200], [250, 200]);
    f.move([120, 200], [280, 200]);
    f.up();
    return f;
  };
  const f = pinch();
  const phases = f.gestures();
  assert.deepEqual(phases[0], [Gesture.ZOOM, Phase.BEGAN]);
  assert.deepEqual(phases.at(-1), [Gesture.ZOOM, Phase.ENDED]);
  const grew = f.sent.filter((e) => e.kind === Input.GESTURE && e.keycode === Phase.CHANGED).reduce((k, e) => k * (1 + e.a), 1);
  assert.ok(grew > 1.5, `grew ${grew}`);
  assert.deepEqual(pinch({ beside: false }).gestures(), []);
  assert.deepEqual(pinch({ os: 'linux' }).gestures(), []);
});

test('turning two fingers turns, clockwise taking degrees away', () => {
  const f = setup();
  const turned = (deg) => [0, 180].map((d) => [200 + 60 * Math.cos(((d + deg) * Math.PI) / 180), 200 + 60 * Math.sin(((d + deg) * Math.PI) / 180)]);
  f.down(...turned(0));
  for (const d of [8, 16, 24, 32]) f.move(...turned(d));
  f.up();
  const all = f.sent.filter((e) => e.kind === Input.GESTURE);
  assert.ok(all.every((e) => e.button === Gesture.ROTATE), JSON.stringify(all));
  assert.ok(all.filter((e) => e.keycode === Phase.CHANGED).reduce((n, e) => n + e.a, 0) < -8);
});

test('two fingers tapped once right-click, twice zoom in on what\'s there', async () => {
  const f = setup();
  const tap = () => { f.down([180, 200], [220, 200]); f.up(); };
  tap();
  assert.deepEqual(f.clicks(), [], 'waits for a second tap');
  await wait(340);
  assert.deepEqual(f.clicks(), [2]);
  f.sent.length = 0;
  tap();
  tap();
  await wait(340);
  assert.deepEqual(f.clicks(), []);
  assert.deepEqual(f.gestures(), [[Gesture.SMART_ZOOM, Phase.ENDED]]);
  // Nothing to wait for on another computer.
  const w = setup({ os: 'windows' });
  w.down([180, 200], [220, 200]);
  w.up();
  assert.deepEqual(w.clicks(), [2]);
});

test('three fingers tapped look up; four pinched open the apps', () => {
  const f = setup();
  f.down([100, 200], [140, 200], [180, 200]);
  f.up();
  assert.deepEqual(f.keys(), [K.ControlLeft, K.MetaLeft, K.KeyD]);
  const g = setup();
  g.down([100, 100], [300, 100], [100, 300], [300, 300]);
  g.move([170, 170], [230, 170], [170, 230], [230, 230]);
  g.up();
  assert.deepEqual(g.gestures(), [[Gesture.APPS, Phase.ENDED]]);
  assert.deepEqual(g.keys(), []);
});

test('a flick scrolls on, and a touch stops it', async () => {
  const f = setup();
  f.down([180, 300], [220, 300]);
  for (let y = 285; y > 180; y -= 15) { await wait(8); f.move([180, y], [220, y]); }
  f.up();
  const before = f.sent.filter((e) => e.kind === Input.SCROLL).length;
  assert.deepEqual(f.gestures(), [[Gesture.SCROLL, Phase.BEGAN], [Gesture.SCROLL, Phase.ENDED], [Gesture.MOMENTUM, Phase.BEGAN]]);
  await wait(80);
  const rolled = f.sent.filter((e) => e.kind === Input.SCROLL);
  assert.ok(rolled.length > before);
  assert.ok(rolled.every((e) => e.b > 0));
  f.down([200, 200]);
  assert.deepEqual(f.gestures().at(-1), [Gesture.MOMENTUM, Phase.ENDED]);
  const stopped = f.sent.length;
  await wait(60);
  assert.equal(f.sent.filter((e, i) => i >= stopped && e.kind === Input.SCROLL).length, 0);
  f.up();
});

test('scrolling can go the other way', async () => {
  const f = setup();
  f.input.setReverseScroll(true);
  f.down([180, 300], [220, 300]);
  f.move([180, 270], [220, 270]);
  f.move([180, 240], [220, 240]);
  await wait(20);
  assert.ok(f.sent.filter((e) => e.kind === Input.SCROLL).every((e) => e.b < 0));
  f.up();
});

test('a laptop\'s own pinch zooms; Ctrl held with a wheel still scrolls', async () => {
  const f = setup({ trackpad: false, beside: false });
  const wheel = () => f.screens.dispatchEvent(Object.assign(new Event('wheel', { cancelable: true }), { ctrlKey: true, deltaX: 0, deltaY: -10, deltaMode: 0, clientX: 200, clientY: 200 }));
  wheel();
  wheel();
  await wait(200);
  assert.deepEqual(f.gestures(), [[Gesture.ZOOM, Phase.BEGAN], [Gesture.ZOOM, Phase.CHANGED], [Gesture.ZOOM, Phase.CHANGED], [Gesture.ZOOM, Phase.ENDED]]);
  f.sent.length = 0;
  win.dispatchEvent(Object.assign(new Event('keydown', { cancelable: true }), { key: 'Control', code: 'ControlLeft', ctrlKey: true }));
  wheel();
  await wait(20);
  assert.deepEqual(f.gestures(), []);
  assert.equal(f.sent.filter((e) => e.kind === Input.SCROLL).length, 1);
});

test('leaving mid-pinch ends it on the Mac', () => {
  const f = setup();
  f.down([180, 200], [220, 200]);
  f.move([150, 200], [250, 200]);
  f.move([120, 200], [280, 200]);
  f.input.setBeside(false);
  assert.deepEqual(f.gestures().at(-1), [Gesture.ZOOM, Phase.ENDED]);
});
