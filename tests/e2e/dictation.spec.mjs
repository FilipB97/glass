// Dictation, with a stand-in for the browser's own speech recognition: `speech.hear(text)`.

import { Host, expectVideo, test, expect, toolbarClick, tapSheetSwitch } from './harness.mjs';

test.use({
  viewport: { width: 1440, height: 900 },
  permissions: ['microphone'],
  launchOptions: { args: ['--autoplay-policy=no-user-gesture-required', '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'] },
});

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
});

/** `online`: it can't do it on this device. */
async function open(page, host, { online = false, used = true, none = false, there = false } = {}) {
  // Unless it's about the computer doing the listening, it can't.
  await host.post(`/test/speech-missing?on=${!there}`);
  await page.addInitScript(({ online, used, none }) => {
    window.speech = { starts: [], hear: (text, final = false) => window.speech.now?.say(text, final), fail: (error) => window.speech.now?.fail(error) };
    class Fake {
      results = [];
      start() {
        window.speech.now = this;
        window.speech.starts.push({ lang: this.lang, local: this.processLocally === true });
      }
      say(text, isFinal) {
        this.results = [Object.assign([{ transcript: text }], { isFinal })];
        this.onresult?.({ results: this.results });
      }
      fail(error) { this.onerror?.({ error }); this.finish(); }
      finish() { setTimeout(() => this.onend?.(), 5); }
      stop() {
        // The last word comes only once it's told to stop.
        if (window.speech.last) this.say(window.speech.last, true);
        window.speech.last = undefined;
        this.finish();
      }
      abort() { this.finish(); }
      static async available() { return online ? 'unavailable' : 'available'; }
      static async install() { return true; }
    }
    if (!online) Fake.prototype.processLocally = false;
    else delete Fake.available;
    window.SpeechRecognition = window.webkitSpeechRecognition = none ? undefined : Fake;
    if (used && !localStorage.getItem('glass.dictation')) localStorage.setItem('glass.dictation', JSON.stringify({ used: true, key: 'AltRight' }));
  }, { online, used, none });
  await page.goto(host.url());
  await expectVideo(page);
  await expect(page.locator('#btn-dictate')).not.toHaveClass(/hidden/);
  await host.clearInput();
}

const typed = async (host) => (await host.input('text')).events.map((e) => e.text);
const panel = (page) => page.locator('#dictation');
async function press(page, selector = '#btn-dictate') {
  const box = await page.locator(selector).boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
}
const hear = (page, text) => page.evaluate((t) => window.speech.hear(t), text);

it('hold, speak, let go: it is typed, with what came last, and can be undone', async ({ page, host }) => {
  await open(page, host);
  await press(page);
  await expect(panel(page)).toContainText('Listening…');
  await hear(page, 'um, open the');
  await expect(panel(page)).toContainText('um, open the');
  if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/desktop.png` });
  // Clear of the display previews (or the tab they're behind).
  const previews = await page.locator('#thumbs:visible, #thumbs-show:visible').boundingBox();
  const shown = await panel(page).boundingBox();
  expect(shown.y + shown.height).toBeLessThanOrEqual(previews.y);
  await page.waitForTimeout(350);
  expect(await typed(host)).toEqual([]);
  await page.evaluate(() => { window.speech.last = 'Um, open the terminal'; });
  await page.mouse.up();
  await expect.poll(() => typed(host)).toEqual(['Open the terminal']);
  expect(await page.evaluate(() => window.speech.starts)).toMatchObject([{ local: true }]);
  // Right after, the next goes on with a space.
  await press(page);
  await hear(page, 'and close it');
  await page.waitForTimeout(350);
  await page.mouse.up();
  await expect.poll(() => typed(host)).toEqual(['Open the terminal', ' and close it']);
  await panel(page).getByRole('button', { name: 'Undo dictation' }).click();
  await expect.poll(async () => (await host.input('keydown')).events.map((e) => e.keycode)).toEqual([55, 6]);
  await expect(panel(page)).toBeHidden();
});

it('a click keeps it on; cancel types nothing', async ({ page, host }) => {
  await open(page, host);
  await page.locator('#btn-dictate').click();
  await expect(page.locator('#btn-dictate')).toHaveAttribute('aria-pressed', 'true');
  await hear(page, 'never mind');
  await page.waitForTimeout(500);
  await expect(panel(page)).toContainText('never mind');
  await panel(page).getByRole('button', { name: 'Cancel dictation' }).click();
  await expect(panel(page)).toBeHidden();
  await page.locator('#btn-dictate').click();
  await hear(page, 'this one');
  await page.locator('#btn-dictate').click();
  await expect.poll(() => typed(host)).toEqual(['this one']);
  await expect(page.locator('#btn-dictate')).toHaveAttribute('aria-pressed', 'false');
});

it('slid away it never was', async ({ page, host }) => {
  await open(page, host);
  await press(page);
  await hear(page, 'not this');
  await page.waitForTimeout(350);
  await page.mouse.move(300, 400);
  await expect(panel(page)).toContainText('Let go to cancel');
  await page.mouse.up();
  await expect(panel(page)).toBeHidden();
  await page.waitForTimeout(300);
  expect(await typed(host)).toEqual([]);
});

it('online is asked about once, and says who hears it', async ({ page, host }) => {
  await open(page, host, { online: true, used: false });
  await page.locator('#btn-dictate').click();
  const ask = page.getByRole('alertdialog');
  await expect(ask).toContainText('it can send your voice to Google');
  expect(await page.evaluate(() => window.speech.starts)).toEqual([]);
  await ask.getByRole('button', { name: 'Cancel' }).click();
  await page.locator('#btn-dictate').click();
  await ask.getByRole('button', { name: 'Use it' }).click();
  await expect(page.locator('#toasts')).toContainText('Dictation is ready');
  await page.reload();
  await expectVideo(page);
  await page.locator('#btn-dictate').click();
  await hear(page, 'hello');
  await page.locator('#btn-dictate').click();
  await expect.poll(() => typed(host)).toEqual(['hello']);
  await expect(ask).toHaveCount(0);
});

it('nothing is typed into a password field', async ({ page, host }) => {
  await open(page, host);
  await host.post('/test/caret?x=0.5&y=0.5&secret=true');
  await page.locator('#btn-dictate').click();
  await hear(page, 'my secret');
  await expect(page.locator('#toasts')).toContainText('password field');
  await expect(panel(page)).toBeHidden();
  await page.locator('#btn-dictate').click();
  await expect(panel(page)).toBeHidden();
  expect(await typed(host)).toEqual([]);
  // Out of it again.
  await host.post('/test/caret?x=0.5&y=0.5');
  await page.locator('#btn-dictate').click();
  await hear(page, 'not a secret');
  await page.waitForTimeout(500);
  await page.locator('#btn-dictate').click();
  await expect.poll(() => typed(host)).toEqual(['not a secret']);
});

it('a lost connection keeps the words instead of typing them later', async ({ page, host }) => {
  await open(page, host);
  await page.locator('#btn-dictate').click();
  await hear(page, 'half a sentence');
  await host.stop();
  await expect(page.locator('#toasts')).toContainText('What you said is in Dictation’s history', { timeout: 30_000 });
  await host.start();
  await expect(page.locator('#status')).toBeHidden({ timeout: 30_000 });
  expect(await typed(host)).toEqual([]);
  await toolbarClick(page, 'btn-more');
  await page.locator('#more-panel [role^="menuitem"]', { hasText: 'Dictation…' }).click();
  await expect(page.locator('#dictation-setup ol')).toContainText('half a sentence');
});

it('the browser stopping by itself is not the end of it, and an error says why', async ({ page, host }) => {
  await open(page, host);
  await page.locator('#btn-dictate').click();
  await hear(page, 'first part');
  await page.waitForTimeout(350);
  await page.evaluate(() => window.speech.now.finish());
  await expect.poll(() => page.evaluate(() => window.speech.starts.length)).toBe(2);
  await hear(page, 'second part');
  await page.locator('#btn-dictate').click();
  await expect.poll(() => typed(host)).toEqual(['first part second part']);
  await page.locator('#btn-dictate').click();
  await page.evaluate(() => window.speech.fail('not-allowed'));
  await expect(page.locator('#toasts')).toContainText('Allow the microphone');
  await expect(panel(page)).toBeHidden();
});

it('a held key talks, and is a modifier with another key', async ({ page, host }) => {
  await open(page, host);
  await page.keyboard.down('AltRight');
  await expect(panel(page)).toContainText('Listening…');
  await hear(page, 'by key');
  await page.waitForTimeout(350);
  await page.keyboard.up('AltRight');
  await expect.poll(() => typed(host)).toEqual(['by key']);
  expect((await host.input('keydown')).events).toEqual([]);
  await page.keyboard.down('AltRight');
  await page.keyboard.press('KeyE');
  await page.keyboard.up('AltRight');
  await expect.poll(async () => (await host.input('keydown')).events.map((e) => e.keycode)).toEqual([61, 14]);
  await expect.poll(async () => (await host.input('keyup')).events.map((e) => e.keycode)).toEqual([14, 61]);
});

it('settings: own words, no fillers removed, Return after, and history only if it is to be kept', async ({ page, host }) => {
  await open(page, host);
  const settings = page.locator('#dictation-setup');
  const show = async () => {
    await toolbarClick(page, 'btn-more');
    await page.locator('#more-panel [role^="menuitem"]', { hasText: 'Dictation…' }).click();
    await expect(settings).toBeVisible();
  };
  await show();
  await settings.getByLabel('Your words').fill('GlassDesk\nkubectl');
  await settings.getByLabel('Remove “um” and “uh”').uncheck();
  await settings.getByLabel('Press Return after').check();
  await settings.getByLabel('Language').selectOption('en-GB');
  await settings.getByRole('button', { name: 'Done' }).click();
  await expect(settings).toBeHidden();
  const say = async (text) => {
    await expect(async () => {
      await page.locator('#btn-dictate').click();
      await expect(panel(page)).toContainText('Listening…', { timeout: 500 });
    }).toPass();
    await hear(page, text);
    await page.locator('#btn-dictate').click();
  };
  await say('um glass desk');
  await expect.poll(() => typed(host)).toEqual(['um GlassDesk']);
  await expect.poll(async () => (await host.input('keydown')).events.map((e) => e.keycode)).toEqual([36]);
  expect((await page.evaluate(() => window.speech.starts)).at(-1).lang).toBe('en-GB');
  expect(await page.evaluate(() => localStorage.getItem('glass.dictationHistory'))).toBeNull();
  await show();
  await expect(settings.locator('ol li')).toHaveCount(1);
  await settings.getByLabel('Keep history on this device').check();
  expect(await page.evaluate(() => localStorage.getItem('glass.dictationHistory'))).toContain('um GlassDesk');
  if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/settings.png` });
  await settings.getByRole('button', { name: 'Clear' }).click();
  expect(await page.evaluate(() => localStorage.getItem('glass.dictationHistory'))).toBeNull();
});

it('on a phone it is on the keyboard\'s row, left of the one that hides it', async ({ browser, host }) => {
  const page = await (await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 3, hasTouch: true, isMobile: true, userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1' })).newPage();
  await page.addInitScript(() => {
    // A keyboard that takes the lower part of the screen.
    const vv = Object.assign(new EventTarget(), { height: 844, width: 390, offsetTop: 0, offsetLeft: 0, scale: 1, pageTop: 0 });
    Object.defineProperty(window, 'visualViewport', { value: vv });
    window.keyboard = (h) => { vv.height = 844 - h; vv.dispatchEvent(new Event('resize')); };
  });
  await open(page, host);
  await page.evaluate(() => { const k = document.getElementById('keys'); k.inputMode = ''; k.focus(); window.keyboard(336); });
  const bar = page.locator('#key-bar');
  await expect(bar).toBeVisible();
  expect(await bar.locator('button').evaluateAll((all) => all.map((b) => b.getAttribute('aria-label')))).toEqual(['Escape', 'Tab', 'Left', 'Up', 'Down', 'Right', 'Autocorrect', 'Dictate', 'Hide keyboard']);
  const box = await bar.boundingBox();
  expect(box.x).toBeGreaterThanOrEqual(0);
  expect(box.x + box.width).toBeLessThanOrEqual(390);
  const finger = (type) => bar.locator('.dictate').dispatchEvent(type, { pointerType: 'touch', pointerId: 5, isPrimary: true, button: 0, clientX: 300, clientY: 480, bubbles: true, cancelable: true });
  // Two taps keep it on.
  for (const type of ['pointerdown', 'pointerup', 'pointerdown', 'pointerup']) await finger(type);
  await hear(page, 'typed from a phone');
  await expect(panel(page)).toContainText('typed from a phone');
  await expect(panel(page).getByRole('button', { name: 'Finish dictation' })).toBeVisible();
  if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/phone.png` });
  const shown = await panel(page).boundingBox();
  expect(shown.height).toBeLessThan(60); // on one line
  expect(shown.y + shown.height).toBeLessThan(box.y);
  await panel(page).getByRole('button', { name: 'Finish dictation' }).click();
  await expect.poll(() => typed(host)).toEqual(['typed from a phone']);
  await expect(page.locator('#keys')).toBeFocused();
});

it('in the chat it goes into the message, not to the computer', async ({ page, host }) => {
  await open(page, host);
  await toolbarClick(page, 'btn-chat');
  const field = page.locator('.chat-form input');
  await field.fill('Hi');
  await page.locator('.chat-form .dictate').click();
  await hear(page, 'see you there');
  await page.waitForTimeout(400);
  if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/chat.png` });
  await page.locator('.chat-form .dictate').click();
  await expect(field).toHaveValue('Hi see you there');
  expect(await typed(host)).toEqual([]);
});

test.describe('understood by the computer', () => {
  const asked = async (host) => (await host.get('/test/records?kind=speech')).records;

  it('in a browser that can\'t (Firefox), its sound goes there and the words are typed', async ({ page, host }) => {
    await open(page, host, { none: true, there: true, used: false });
    await page.locator('#btn-dictate').click();
    await expect(page.locator('#toasts')).toContainText('Dictation is ready');
    expect(await asked(host)).toEqual([{ prepare: 'en-US' }]);
    await page.locator('#btn-dictate').click();
    await expect(panel(page)).toContainText('Um, what was');
    await page.waitForTimeout(1500); // the made-up microphone beeps once a second
    await page.locator('#btn-dictate').click();
    await expect.poll(() => typed(host)).toEqual(['What was said there.']);
    const [, start, sound] = await asked(host);
    expect(start).toEqual({ start: 'en-US', words: [] });
    expect(sound.ms).toBeGreaterThan(1200);
    expect(sound.loudest).toBeGreaterThan(500);
    expect(await page.evaluate(() => localStorage.getItem('glass.dictation'))).toContain('"online":false');
  });

  it('comes before a service online, without a question; this device comes before both', async ({ page, host }) => {
    await open(page, host, { online: true, there: true });
    await page.locator('#btn-dictate').click();
    await expect(panel(page)).toContainText('Um, what was');
    await panel(page).getByRole('button', { name: 'Cancel dictation' }).click();
    await expect(page.getByRole('alertdialog')).toHaveCount(0);
    expect(await page.evaluate(() => window.speech.starts)).toEqual([]);
    expect(await typed(host)).toEqual([]);
  });

  it('can be chosen, and unchosen', async ({ page, host }) => {
    await open(page, host, { there: true });
    await page.locator('#btn-dictate').click();
    await expect.poll(() => page.evaluate(() => window.speech.starts.length)).toBe(1);
    await panel(page).getByRole('button', { name: 'Cancel dictation' }).click();
    const settings = page.locator('#dictation-setup');
    await toolbarClick(page, 'btn-more');
    await page.locator('#more-panel [role^="menuitem"]', { hasText: 'Dictation…' }).click();
    await settings.getByLabel('Understood by').selectOption('computer');
    await settings.getByLabel('Your words').fill('kubectl');
    if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/where.png` });
    await settings.getByRole('button', { name: 'Done' }).click();
    await expect.poll(async () => (await asked(host)).length).toBe(1);
    await page.waitForTimeout(200);
    await page.locator('#btn-dictate').click();
    await expect(panel(page)).toContainText('Um, what was');
    await page.locator('#btn-dictate').click();
    await expect.poll(() => typed(host)).toEqual(['What was said there.']);
    expect((await asked(host))[1]).toEqual({ start: 'en-US', words: ['kubectl'] });
    expect(await page.evaluate(() => window.speech.starts.length)).toBe(1);
  });

  it('isn\'t for guests, and without either there is no button', async ({ browser, page, host }) => {
    await open(page, host, { there: true });
    const { url } = JSON.parse(host.cli('link', '--tailnet', '--json', '--for', '1h'));
    const guest = await (await browser.newContext()).newPage();
    await guest.addInitScript(() => { window.SpeechRecognition = window.webkitSpeechRecognition = undefined; });
    await guest.goto(`${host.base}/#l=${url.match(/#l=([0-9a-f]{32})$/)[1]}`);
    await expectVideo(guest);
    await expect(guest.locator('#btn-keyboard')).toBeVisible();
    await expect(guest.locator('#btn-dictate')).toBeHidden();
  });
});
