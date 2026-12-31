// Exercise the real DOM handlers and observe the existing input wire boundary.
import { test, expect } from '@playwright/test';
import { readFile } from 'node:fs/promises';

async function open(page, { os = 'windows', capable = true, mac = true } = {}) {
  await page.route('https://input.test/**', async route => {
    const name = new URL(route.request().url()).pathname.slice(1);
    if (name && !/^[a-z-]+\.js$/.test(name)) return route.fulfill({ body: '' });
    await route.fulfill(name ? {
      contentType: 'text/javascript', body: await readFile(new URL(`../../web/${name}`, import.meta.url), 'utf8'),
    } : { contentType: 'text/html', body: '<div id="screens"></div><textarea id="keys"></textarea><div id="tp-cursor"></div>' });
  });
  await page.goto('https://input.test/');
  await page.evaluate(async ({ os, capable, mac }) => {
    const { attachInput } = await import('/input.js');
    window.events = [];
    window.input = attachInput({
      screens: document.querySelector('#screens'), keySink: document.querySelector('#keys'), macViewer: mac,
      send: (kind, fields) => events.push(kind === 12
        ? { text: new TextDecoder().decode(fields.bytes.slice(2, 2 + (fields.bytes[1] & 127))) }
        : { kind, ...fields }),
      control() {}, nextClipboard: () => new Promise(() => {}),
    });
    input.setHostOs(os);
    input.setViewerTyping?.(capable);
  }, { os, capable, mac });
}
async function key(page, type, code, value, extra = {}) {
  await page.evaluate(({ type, code, value, extra }) => window.dispatchEvent(new KeyboardEvent(type, {
    code, key: value, bubbles: true, cancelable: true, ...extra,
  })), { type, code, value, extra });
}
async function press(page, code, value, extra = {}) {
  await key(page, 'keydown', code, value, extra);
  await key(page, 'keyup', code, value, extra);
}

test('German viewer characters and repeats reach Windows as text, not physical Y/Z', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'KeyY', 'z');
  await key(page, 'keydown', 'KeyY', 'z', { repeat: true });
  await key(page, 'keyup', 'KeyY', 'z');
  await press(page, 'BracketLeft', 'ü');
  expect(await page.evaluate(() => events)).toEqual([{ text: 'z' }, { text: 'z' }, { text: 'ü' }]);
});

for (const options of [{ os: 'macos' }, { os: 'linux' }, { capable: false }, { mac: false }]) {
  test(`physical fallback ${JSON.stringify(options)}`, async ({ page }) => {
    await open(page, options);
    await press(page, 'KeyY', 'z');
    expect(await page.evaluate(() => events)).toEqual([{ kind: 5, keycode: 16 }, { kind: 6, keycode: 16 }]);
  });
}

test('Space remains held through modifier changes; shortcuts stay physical', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'Space', ' ');
  await key(page, 'keydown', 'ShiftLeft', 'Shift', { shiftKey: true });
  await key(page, 'keyup', 'ShiftLeft', 'Shift');
  await key(page, 'keyup', 'Space', ' ');
  await key(page, 'keydown', 'AltLeft', 'Alt', { altKey: true });
  await press(page, 'KeyD', '∂', { altKey: true });
  await key(page, 'keyup', 'AltLeft', 'Alt');
  expect(await page.evaluate(() => events)).toEqual([
    { kind: 5, keycode: 49 }, { kind: 5, keycode: 56 }, { kind: 6, keycode: 56 }, { kind: 6, keycode: 49 },
    { kind: 5, keycode: 58 }, { kind: 5, keycode: 2 }, { kind: 6, keycode: 2 }, { kind: 6, keycode: 58 },
  ]);
});

test('Shift types the viewer character and a later Ctrl does not change the press route', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'ShiftLeft', 'Shift', { shiftKey: true });
  await key(page, 'keydown', 'Digit2', '"', { shiftKey: true });
  await key(page, 'keyup', 'ShiftLeft', 'Shift');
  await key(page, 'keyup', 'Digit2', '2');
  await key(page, 'keydown', 'KeyY', 'z');
  await key(page, 'keydown', 'ControlLeft', 'Control', { ctrlKey: true });
  await key(page, 'keyup', 'KeyY', 'z', { ctrlKey: true });
  await key(page, 'keyup', 'ControlLeft', 'Control');
  expect(await page.evaluate(() => events)).toEqual([
    { kind: 5, keycode: 56 }, { text: '"' }, { kind: 6, keycode: 56 }, { text: 'z' },
    { kind: 5, keycode: 59 }, { kind: 6, keycode: 59 },
  ]);
});

test('committed ASCII and dead-key text bypass US key conversion only for capable Windows', async ({ page }) => {
  await open(page);
  await page.locator('#keys').focus();
  await page.keyboard.insertText('z@');
  await page.evaluate(() => document.querySelector('#keys').dispatchEvent(new CompositionEvent('compositionend', { data: 'č' })));
  expect(await page.evaluate(() => events)).toEqual([{ text: 'z@' }, { text: 'č' }]);
});

test('a physical shortcut repeat cannot turn into text after releasing Ctrl', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'ControlLeft', 'Control', { ctrlKey: true });
  await key(page, 'keydown', 'KeyY', 'z', { ctrlKey: true });
  await key(page, 'keyup', 'ControlLeft', 'Control');
  await key(page, 'keydown', 'KeyY', 'z', { repeat: true });
  await key(page, 'keyup', 'KeyY', 'z');
  expect(await page.evaluate(() => events)).toEqual([
    { kind: 5, keycode: 59 }, { kind: 5, keycode: 16 }, { kind: 6, keycode: 59 },
    { kind: 5, keycode: 16 }, { kind: 6, keycode: 16 },
  ]);
});

test('Dead starts local composition without a host key; reconnect clears the capability', async ({ page }) => {
  await open(page);
  await press(page, 'Equal', 'Dead');
  expect(await page.evaluate(() => ({ events, focus: document.activeElement.id }))).toEqual({ events: [], focus: 'keys' });
  await page.evaluate(() => input.setHostOs('windows'));
  await press(page, 'KeyY', 'z');
  expect(await page.evaluate(() => events)).toEqual([{ kind: 5, keycode: 16 }, { kind: 6, keycode: 16 }]);
});

test('Option dead-key chords stay physical instead of starting local composition', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'AltLeft', 'Alt', { altKey: true });
  await press(page, 'KeyE', 'Dead', { altKey: true });
  await key(page, 'keyup', 'AltLeft', 'Alt');
  expect(await page.evaluate(() => events)).toEqual([
    { kind: 5, keycode: 58 }, { kind: 5, keycode: 14 }, { kind: 6, keycode: 14 }, { kind: 6, keycode: 58 },
  ]);
});

test('Cmd release retires a text press whose keyup was swallowed before the next shortcut', async ({ page }) => {
  await open(page);
  await key(page, 'keydown', 'KeyY', 'z');
  await key(page, 'keydown', 'MetaLeft', 'Meta', { metaKey: true });
  // The browser swallowed Y-up while Cmd was held.
  await key(page, 'keyup', 'MetaLeft', 'Meta');
  await page.evaluate(() => { events.length = 0; });
  await key(page, 'keydown', 'ControlLeft', 'Control', { ctrlKey: true });
  await press(page, 'KeyY', 'z', { ctrlKey: true });
  await key(page, 'keyup', 'ControlLeft', 'Control');
  expect(await page.evaluate(() => events)).toEqual([
    { kind: 5, keycode: 59 }, { kind: 5, keycode: 16 }, { kind: 6, keycode: 16 }, { kind: 6, keycode: 59 },
  ]);
});

// A keyboard's own steps: compose [text, from, to] over what's in the field, or settle on [text].
async function compose(page, steps) {
  const cdp = await page.context().newCDPSession(page);
  for (const [text, from, to] of steps) {
    if (from === undefined) await cdp.send('Input.insertText', { text });
    else await cdp.send('Input.imeSetComposition', { text, selectionStart: text.length, selectionEnd: text.length, replacementStart: from, replacementEnd: to });
  }
}
/** What the computer ends up with, `<` for Backspace. */
const typed = (page) => page.evaluate(() => events.map((e) => e.text ?? (e.kind === 5 ? (e.keycode === 51 ? '<' : `[${e.keycode}]`) : '')).join(''));

test.describe('an Android keyboard', () => {
  test.use({ userAgent: 'Mozilla/5.0 (Linux; Android 16; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Mobile Safari/537.36' });
  test.beforeEach(async ({ page }) => {
    await open(page, { mac: true });
    await page.locator('#keys').focus();
  });

  for (const [name, steps, want] of [
    ['goes on with a number it had finished', [['1', 0, 0], ['1'], ['11', 0, 1], ['110', 0, 2], ['110']], '110'],
    ['goes on with a Korean word', [['가', 0, 0], ['가'], ['가나', 0, 1], ['가나']], '가나'],
    ['changes the end of a word', [['각', 0, 0], ['각'], ['가나', 0, 1], ['가나']], '각<가나'],
    ['deletes from a word it had finished', [['hello', 0, 0], ['hello'], ['hell', 0, 5], ['hell']], 'hello<'],
    ['deletes an emoji whole', [['a👍🏽', 0, 0], ['a👍🏽'], ['a', 0, 5], ['a']], 'a👍🏽<'],
    ['types the same word twice', [['to', 0, 0], ['to'], ['to', 2, 2], ['to']], 'toto'],
    // Digits often come without composing first.
    ['goes on with a digit it typed outright', [['1'], ['11', 0, 1], ['110', 0, 2], ['110']], '110'],
    ['settles again on a digit it typed outright', [['1'], ['1', 0, 1], ['1'], ['2']], '12'],
    ['types digits outright', [['1'], ['1'], ['0']], '110'],
    ['goes on after a space', [['a'], [' '], ['1'], ['12', 2, 3], ['12']], 'a 12'],
  ]) {
    test(name, async ({ page }) => {
      await compose(page, steps);
      expect(await typed(page)).toBe(want);
    });
  }

  const tap = (page) => page.evaluate(() => window.dispatchEvent(new PointerEvent('pointerdown')));
  const backspace = (page) => page.evaluate(() => document.execCommand('delete'));

  for (const [name, act, sent] of [
    ['a key', (page) => press(page, 'ArrowLeft', 'ArrowLeft'), '[123]'],
    ['a tap', tap, ''],
    ['Enter', (page) => page.evaluate(() => document.execCommand('insertLineBreak')), '[36]'],
  ]) {
    test(`after ${name}, goes on with a word without typing it again or replacing any of it`, async ({ page }) => {
      await compose(page, [['hello', 0, 0], ['hello']]);
      await act(page);
      await compose(page, [['hellox', 0, 5], ['hellox']]);
      expect(await typed(page)).toBe(`hello${sent}x`);
      await act(page);
      await compose(page, [['help', 0, 6], ['help']]);
      expect(await typed(page)).toBe(`hello${sent}x${sent}p`);
    });
  }

  test('after a tap, Backspace still deletes, and new text can be changed', async ({ page }) => {
    await compose(page, [['hello', 0, 0], ['hello']]);
    await tap(page);
    await backspace(page);
    expect(await typed(page)).toBe('hello<');
    await compose(page, [['a', 4, 4], ['a'], ['b', 4, 5], ['b']]);
    expect(await typed(page)).toBe('hello<a<b');
  });

  test('goes on with a digit after a space and Backspace', async ({ page }) => {
    await compose(page, [['1', 0, 0], ['1'], [' ']]);
    await backspace(page);
    await compose(page, [['12', 0, 1], ['12']]);
    expect(await typed(page)).toBe('1 <2');
  });

  test('starts over when the keyboard does', async ({ page }) => {
    await compose(page, [['hello', 0, 0], ['hello']]);
    await page.evaluate(() => document.getElementById('keys').blur());
    expect(await page.locator('#keys').inputValue()).toBe('');
  });

  test('deletes text it typed outright once', async ({ page }) => {
    await compose(page, [['12']]);
    await page.evaluate(() => document.execCommand('delete'));
    await compose(page, [['3']]);
    expect(await typed(page)).toBe('12<3');
    expect(await page.locator('#keys').inputValue()).toBe('13');
  });

  test('deletes nothing when tapped away from a word it went back to', async ({ page }) => {
    await compose(page, [['hello', 0, 0], ['hello'], ['helps', 0, 5]]);
    await page.evaluate(() => window.dispatchEvent(new PointerEvent('pointerdown')));
    await compose(page, [['helps']]);
    expect(await typed(page)).toBe('hellops');
  });
});

test('elsewhere the field is emptied after each word', async ({ page }) => {
  await open(page);
  await page.locator('#keys').focus();
  await compose(page, [['日本', 0, 0], ['日本']]);
  expect(await typed(page)).toBe('日本');
  expect(await page.locator('#keys').inputValue()).toBe('');
});
