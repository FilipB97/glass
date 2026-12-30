// Pasting from a phone: Paste above its keyboard, and the offer on coming back. The computer
// pastes what's on the phone's clipboard.

import { Host, expect, expectVideo, test } from './harness.mjs';

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
});

const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const iphone = {
  viewport: { width: 390, height: 844 }, deviceScaleFactor: 3, hasTouch: true, isMobile: true,
  userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.3 Mobile/15E148 Safari/604.1',
};

/** A phone whose clipboard, like Safari's, is read only in a tap. */
async function open(browser, host, { url = host.url(), sync = false } = {}) {
  const page = await (await browser.newContext(iphone)).newPage();
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write'], { origin: host.base });
  await page.addInitScript((sync) => {
    Object.defineProperty(navigator, 'userAgentData', { value: undefined });
    if (sync) localStorage.setItem('glass.clipboardSync', '1');
    const read = navigator.clipboard.read.bind(navigator.clipboard);
    navigator.clipboard.read = () => (window.refuse || !navigator.userActivation.isActive
      ? Promise.reject(new DOMException('no', 'NotAllowedError')) : read());
  }, sync);
  await page.goto(url);
  await expectVideo(page);
  await host.clearInput();
  return page;
}
const copy = (page, text) => page.evaluate((t) => navigator.clipboard.writeText(t), text);
const toast = (page, hasText) => page.locator('.toast', { hasText });
const key = (page) => page.locator('#key-bar').getByRole('button', { name: 'Paste' });

/** A headless browser has no keyboard: makes the visible area shrink as one does. */
async function keyboardUp(page) {
  await page.evaluate(() => {
    const keys = document.getElementById('keys');
    keys.inputMode = '';
    keys.focus();
    Object.defineProperty(visualViewport, 'height', { configurable: true, value: innerHeight - 330 });
    visualViewport.dispatchEvent(new Event('resize'));
  });
  await expect(page.locator('#key-bar')).toBeVisible();
}

it('Paste above the keyboard pastes the phone\'s clipboard, once, and leaves the keyboard up', async ({ browser, host }) => {
  const page = await open(browser, host);
  const text = 'Zażółć gęślą jaźń 👋🏽\nsecond line\n\ttabbed';
  await copy(page, text);
  await keyboardUp(page);
  const bar = await page.locator('#key-bar').boundingBox();
  expect(bar.x, 'the bar fits the phone').toBeGreaterThanOrEqual(0);
  expect(bar.x + bar.width).toBeLessThanOrEqual(390);
  await key(page).tap();
  await expect.poll(async () => (await host.input()).pastes).toBe(1);
  expect(await host.get('/test/clipboard')).toBe(text);
  await page.waitForTimeout(400);
  expect((await host.input()).pastes).toBe(1);
  expect(await page.evaluate(() => document.activeElement.id)).toBe('keys');
});

it('a picture pastes as a picture', async ({ browser, host }) => {
  const page = await open(browser, host);
  await page.evaluate(async (b64) => {
    const blob = await (await fetch(`data:image/png;base64,${b64}`)).blob();
    await navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]);
  }, PNG);
  await keyboardUp(page);
  await key(page).tap();
  await expect.poll(async () => Boolean((await host.get('/test/clipboard/rich')).image)).toBe(true);
  await expect.poll(async () => (await host.input()).pastes).toBe(1);
});

it('coming back, the offer pastes', async ({ browser, host }) => {
  const page = await open(browser, host, { sync: true });
  await copy(page, 'copied elsewhere');
  await page.evaluate(() => document.dispatchEvent(new Event('visibilitychange')));
  await toast(page, 'Copied something here?').getByRole('button', { name: 'Paste' }).tap();
  await expect.poll(async () => (await host.input()).pastes).toBe(1);
  expect(await host.get('/test/clipboard')).toBe('copied elsewhere');
});

it('what kept it from pasting is said, and nothing goes to the computer', async ({ browser, host }) => {
  const page = await open(browser, host);
  await host.post('/test/clipboard', 'the computer\'s own');
  await copy(page, '');
  await keyboardUp(page);
  await key(page).tap();
  await expect(toast(page, 'Nothing to paste')).toBeVisible();
  await page.evaluate(() => { window.refuse = true; });
  await key(page).tap();
  await expect(toast(page, 'Tap Paste, then')).toBeVisible();
  // An answer so late that the computer may have let this viewer go.
  await copy(page, 'too late');
  await page.evaluate(() => {
    window.refuse = false;
    const now = performance.now.bind(performance);
    const read = navigator.clipboard.read;
    let late = 0;
    performance.now = () => now() + late;
    navigator.clipboard.read = () => { late = 13_000; return read(); };
  });
  await key(page).tap();
  await expect(toast(page, 'took too long')).toBeVisible();
  expect((await host.input()).pastes).toBe(0);
  expect(await host.get('/test/clipboard')).toBe('the computer\'s own');
});

it('a guest without the clipboard gets no Paste', async ({ browser, host }) => {
  const { url } = JSON.parse(host.cli('link', '--tailnet', '--json', '--for', '1h', '--no-clipboard'));
  const page = await open(browser, host, { url: `${host.base}/#l=${url.match(/#l=([0-9a-f]{32})$/)[1]}`, sync: true });
  await page.evaluate(() => document.dispatchEvent(new Event('visibilitychange')));
  await keyboardUp(page);
  await expect(key(page)).toBeHidden();
  await expect(toast(page, 'Copied something here?')).toHaveCount(0);
});
