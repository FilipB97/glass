// An iPhone's on-screen keyboard corrects what's typed, and the computer ends up with the same
// text. The events are the ones Safari sends, recorded in the simulator (iOS 27.2): a correction
// comes after the keydown of the space or Return that accepts it, and before its own text.

import { readFile } from 'node:fs/promises';
import { Host, expect, expectVideo, test } from './harness.mjs';

async function open(page, { correct = true, keyboard = true } = {}) {
  await page.route('https://input.test/**', async (route) => {
    const name = new URL(route.request().url()).pathname.slice(1);
    if (name && !/^[a-z-]+\.js$/.test(name)) return route.fulfill({ body: '' });
    await route.fulfill(name
      ? { contentType: 'text/javascript', body: await readFile(new URL(`../../web/${name}`, import.meta.url), 'utf8') }
      : { contentType: 'text/html', body: '<div id="screens" style="height:100px"></div><textarea id="keys"></textarea><div id="tp-cursor"></div>' });
  });
  await page.goto('https://input.test/');
  await page.evaluate(async ({ correct, keyboard }) => {
    const { attachInput } = await import('/input.js');
    const { MAC_KEYCODES } = await import('/keymap.js');
    const { Input } = await import('/proto.js');
    const names = Object.fromEntries(Object.entries(MAC_KEYCODES).map(([k, v]) => [v, k]));
    window.keys = []; // what's pressed there besides letters
    window.mac = ''; // the text there, with its cursor at the end
    window.erased = 0;
    let shift = false;
    const char = (code) => {
      const c = code === 'Space' ? ' ' : /^Key/.test(code) ? code.slice(3).toLowerCase() : { Period: '.', Comma: ',' }[code];
      return shift ? c?.toUpperCase() : c;
    };
    window.input = attachInput({
      screens: document.querySelector('#screens'), keySink: document.querySelector('#keys'), macViewer: true,
      onScreenKeyboard: () => keyboard, control() {}, nextClipboard: () => new Promise(() => {}),
      send(kind, fields) {
        if (kind === Input.TEXT) { mac += new TextDecoder().decode(fields.bytes.slice(2, 2 + (fields.bytes[1] & 127))); return; }
        if (kind !== Input.KEY_DOWN && kind !== Input.KEY_UP) return;
        const code = names[fields.keycode];
        if (/^Shift/.test(code)) { shift = kind === Input.KEY_DOWN; return; }
        if (kind === Input.KEY_UP) return;
        if (code === 'Backspace') {
          erased++;
          mac = Array.from(new Intl.Segmenter().segment(mac), (s) => s.segment).slice(0, -1).join('');
        } else if (char(code)) mac += char(code);
        else keys.push(code);
      },
    });
    input.setHostOs('macos');
    input.setCorrection(correct);
    const field = document.querySelector('#keys');
    field.focus();

    /** One change the keyboard makes: the page may refuse it, or sees it done. */
    const edit = (inputType, data, from, to = field.selectionEnd) => {
      const e = new InputEvent('beforeinput', { inputType, data, bubbles: true, cancelable: true });
      if (!field.dispatchEvent(e)) return false;
      field.setRangeText(data ?? '', from, to, 'end');
      field.dispatchEvent(new InputEvent('input', { inputType, data, bubbles: true }));
      return true;
    };
    const codeOf = (c) => (c === ' ' ? 'Space' : c === '.' ? 'Period' : /[a-z]/i.test(c) ? `Key${c.toUpperCase()}` : '');
    const press = (code, key, then) => {
      const init = { code, key, bubbles: true, cancelable: true };
      if (field.dispatchEvent(new KeyboardEvent('keydown', init))) then();
      field.dispatchEvent(new KeyboardEvent('keyup', init));
    };
    window.phone = {
      field,
      type(text) { for (const c of text) press(codeOf(c), c, () => edit('insertText', c, field.selectionStart)); },
      /** The word before the cursor turns into `word`, on accepting it with `c`. */
      correct(word, c = ' ') {
        const fix = () => edit('insertReplacementText', word, field.value.search(/\S+$/));
        if (c === '\n') press('Enter', 'Enter', () => { fix(); edit('insertLineBreak', null, field.selectionStart); });
        else press('Space', ' ', () => { fix(); edit('insertText', c, field.selectionStart); });
      },
      /** A word picked from the bar, or swiped: no key at all. */
      suggest(word) { const at = field.value.search(/\S+$/); edit('insertReplacementText', word, at < 0 ? field.value.length : at); edit('insertText', ' ', field.selectionStart); },
      swipe(word) { edit('insertText', word, field.selectionStart); },
      erase() { press('Backspace', 'Backspace', () => { if (field.selectionStart) edit('deleteContentBackward', null, field.selectionStart - 1); }); },
      eraseWord() { edit('deleteWordBackward', null, field.value.search(/\S+\s*$/)); },
      enter() { press('Enter', 'Enter', () => edit('insertLineBreak', null, field.selectionStart)); },
      key(code, extra = {}) { field.dispatchEvent(new KeyboardEvent('keydown', { code, key: code, bubbles: true, cancelable: true, ...extra })); },
    };
  }, { correct, keyboard });
}
const mac = (page) => page.evaluate(() => mac);

test('what the phone corrects is corrected on the computer', async ({ page }) => {
  await open(page);
  await page.evaluate(() => { phone.type('teh'); });
  expect(await mac(page), 'letters go at once').toBe('teh');
  await page.evaluate(() => { phone.correct('the'); phone.type('zolty'); phone.correct('żółty'); phone.type('kot'); });
  expect(await mac(page)).toBe('the żółty kot');
});

test('Return takes the correction first, then goes as a key', async ({ page }) => {
  await open(page);
  await page.evaluate(() => { phone.type('teh'); phone.correct('the', '\n'); });
  expect(await mac(page)).toBe('the');
  expect(await page.evaluate(() => keys)).toEqual(['Enter']);
});

test('suggestions and swiped words arrive with their spaces', async ({ page }) => {
  await open(page);
  await page.evaluate(() => { phone.type('do'); phone.suggest('dobrze'); phone.swipe('proszę'); phone.swipe(' bardzo'); });
  expect(await mac(page)).toBe('dobrze proszę bardzo');
});

test('Delete works through what was typed here and past it', async ({ page }) => {
  await open(page);
  await page.evaluate(() => { mac = 'before '; phone.type('a kot'); phone.eraseWord(); });
  expect(await mac(page)).toBe('before a ');
  await page.evaluate(() => { for (let i = 0; i < 4; i++) phone.erase(); });
  expect(await mac(page)).toBe('befor');
  await page.evaluate(() => { phone.type('e'); });
  expect(await mac(page)).toBe('before');
});

test('an accented letter and an emoji are one Delete each', async ({ page }) => {
  await open(page);
  await page.evaluate(() => { phone.swipe('ż'); phone.swipe('👨‍👩‍👧'); erased = 0; phone.eraseWord(); });
  expect(await page.evaluate(() => [mac, erased])).toEqual(['', 2]);
});

// The computer's cursor may be anywhere after these: a correction must not reach back past them.
const MOVES = {
  'a tap on the screen': () => document.querySelector('#screens').dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, cancelable: true, pointerType: 'touch' })),
  'an arrow key': () => phone.key('ArrowLeft'),
  'a shortcut': () => input.sendCombo([53]),
  'dictated words': () => input.write('x'),
  'a paste': () => {
    const data = new DataTransfer();
    data.setData('text/plain', 'x');
    document.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
  },
  'Return': () => phone.enter(),
  'the keyboard put away': () => { phone.field.blur(); phone.field.focus(); },
};
for (const [name, move] of Object.entries(MOVES)) {
  test(`${name} ends what can be corrected`, async ({ page }) => {
    await open(page);
    await page.evaluate(() => { phone.type('important teh'); });
    await page.evaluate(move);
    const erased = await page.evaluate(() => {
      erased = 0;
      phone.type('teh');
      phone.correct('the');
      return erased;
    });
    expect(erased, 'only what came after').toBe(2);
  });
}

for (const [name, options, secret] of [['turned off', { correct: false }, false], ['in a password field', {}, true], ['with a keyboard of its own', { keyboard: false }, false]]) {
  test(`${name}: every key goes as it is, and nothing is kept`, async ({ page }) => {
    await open(page, options);
    await page.evaluate((secret) => { input.setSecret(secret); }, secret);
    const kept = await page.evaluate(() => { const before = phone.field.value; phone.type('teh'); phone.correct('the'); return phone.field.value === before; });
    expect(await mac(page)).toBe('teh ');
    expect(kept).toBe(true);
  });
}

test('the field never looks like the start of a sentence by itself', async ({ page }) => {
  await open(page);
  // iOS presses Shift for the first letter of an empty field, which would spoil a password.
  expect(await page.evaluate(() => phone.field.value)).not.toBe('');
  await page.evaluate(() => { input.setSecret(true); });
  expect(await page.evaluate(() => phone.field.value)).not.toBe('');
  await page.evaluate(() => { input.setSecret(false); phone.type('ab'); phone.enter(); });
  expect(await page.evaluate(() => phone.field.value)).not.toMatch(/^$|ab/);
});

// ---- On the whole page, with a computer ----

const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.3 Mobile/15E148 Safari/604.1';
const ANDROID = 'Mozilla/5.0 (Linux; Android 16; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36';

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    // The cursor of the test's computer, not of the Mac the tests run on (a password field
    // while its screen is locked).
    await host.post('/test/caret?x=0.5&y=0.5');
    await use(host);
    await host.stop();
  },
});

/** A phone with its keyboard up. */
async function phoneOn(browser, host, userAgent) {
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 3, hasTouch: true, isMobile: true, userAgent });
  const page = await context.newPage();
  await page.addInitScript(() => {
    const vv = new EventTarget();
    Object.assign(vv, { width: innerWidth, height: innerHeight, offsetTop: 0, offsetLeft: 0, scale: 1 });
    Object.defineProperty(window, 'visualViewport', { value: vv });
    window.keyboard = () => {
      const sink = document.getElementById('keys');
      sink.inputMode = '';
      sink.focus();
      vv.height = innerHeight - 400;
      vv.dispatchEvent(new Event('resize'));
    };
  });
  await page.goto(host.url());
  await expectVideo(page);
  await page.evaluate(() => window.keyboard());
  await expect(page.locator('#key-bar')).toBeVisible();
  return page;
}
const correction = (page) => page.locator('#key-bar').getByRole('button', { name: 'Autocorrect' });
/** Whether what's typed stays in the field, for the phone to correct. */
const keeps = (page) => page.evaluate(() => {
  const field = document.getElementById('keys');
  const before = field.value;
  if (field.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyA', key: 'a', bubbles: true, cancelable: true }))) document.execCommand('insertText', false, 'a');
  return field.value !== before;
});

it('Aa above an iPhone\'s keyboard turns correction off, and it stays off', async ({ browser, host }) => {
  const page = await phoneOn(browser, host, IPHONE);
  await expect(correction(page)).toHaveAttribute('aria-pressed', 'true');
  expect(await page.locator('#keys').getAttribute('autocorrect')).toBe('on');
  expect(await keeps(page)).toBe(true);
  const bar = await page.locator('#key-bar').boundingBox();
  expect(bar.x, 'the bar fits the phone').toBeGreaterThanOrEqual(0);
  expect(await page.locator('#key-bar').evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true);

  await correction(page).click();
  await expect(correction(page)).toHaveAttribute('aria-pressed', 'false');
  expect(await page.evaluate(() => document.activeElement?.id), 'the keyboard stays').toBe('keys');
  expect(await page.locator('#keys').getAttribute('autocorrect')).toBe('off');
  expect(await keeps(page)).toBe(false);

  await page.reload();
  await expectVideo(page);
  await page.evaluate(() => window.keyboard());
  await expect(correction(page)).toHaveAttribute('aria-pressed', 'false');
});

it('a password field on the computer turns it off for as long as the cursor is there', async ({ browser, host }) => {
  const page = await phoneOn(browser, host, IPHONE);
  const click = () => page.locator('#key-bar').getByRole('button', { name: 'Tab' }).dispatchEvent('pointerdown');
  await host.post('/test/caret?x=0.5&y=0.5&secret=true');
  await click();
  await expect.poll(() => keeps(page)).toBe(false);
  await host.post('/test/caret?x=0.5&y=0.5');
  await click();
  await expect.poll(() => keeps(page)).toBe(true);
});

it('a password field already focused when the keyboard comes up counts too', async ({ browser, host }) => {
  await host.post('/test/caret?x=0.5&y=0.5&secret=true');
  const page = await phoneOn(browser, host, IPHONE);
  await expect.poll(() => keeps(page)).toBe(false);
});

it('Android keyboards, which compose words themselves, are left as they are', async ({ browser, host }) => {
  const page = await phoneOn(browser, host, ANDROID);
  await expect(correction(page)).toHaveCount(0);
  expect(await page.locator('#keys').getAttribute('autocorrect')).toBe('off');
});
