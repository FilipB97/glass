// What the computer is made of and what's plugged in: the panel, a stick plugged in and pulled
// out while it's open, and nothing at all for a guest.

import { Host, expectVideo, test as base, expect, menuItem, pickMenuItem, toolbarClick } from './harness.mjs';

const test = base.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
});

const watching = async (host) => (await host.get('/test/records?kind=hardware')).records;

test('shows the hardware, what is slow, and what comes and goes', async ({ page, host }) => {
  await page.goto(host.url());
  await expectVideo(page);
  // Nothing is read until someone looks.
  expect(await watching(host)).toEqual([]);
  await toolbarClick(page, 'btn-more');
  await expect(menuItem(page, '#more-panel', 'Hardware')).toBeVisible();
  if (process.env.GLASS_SHOTS) await page.screenshot({ path: `${process.env.GLASS_SHOTS}/web-menu.png` });
  await menuItem(page, '#more-panel', 'Hardware').click();
  const panel = page.locator('#hardware');
  await expect(panel).toBeVisible();
  // The keyboard goes to the panel, not back to the menu's button.
  await expect(page.locator('#hardware-body')).toBeFocused();
  await expect(panel.locator('.hw-problem')).toHaveCount(2);
  await expect(panel.locator('.hw-problem').first()).toContainText('Samsung T7 runs at 480 Mbit/s, but can do 10 Gbit/s.');
  await expect(panel).toContainText('LG UltraGear runs at 60 Hz, but can do 144 Hz.');
  await expect(panel).not.toContainText(/false|undefined|null/);
  // In the hub it's plugged into.
  await expect(panel.locator('li:has(> [data-id="usb-01"]) ul [data-id="usb-011"]')).toContainText('Portable SSD T7');
  if (process.env.GLASS_SHOTS) await page.screenshot({ path: `${process.env.GLASS_SHOTS}/web.png` });

  // A device's page, and back with the keyboard where it was.
  await panel.locator('.hw-row[data-id="disk0"]').click();
  await expect(panel.locator('.hw-facts')).toContainText('3% of its writing life');
  await page.keyboard.press('Escape');
  await expect(panel.locator('.hw-row[data-id="disk0"]')).toBeFocused();

  await host.post('/test/hardware?plug=stick');
  await expect(page.locator('.toast', { hasText: 'SanDisk Ultra connected' })).toBeVisible();
  await expect(panel.locator('.hw-row[data-id="disk5"]')).toContainText('64 GB');
  // Pulled out with its page open.
  await panel.locator('.hw-row[data-id="disk5"]').click();
  await expect(page.locator('#hardware-title')).toHaveText('SanDisk Ultra');
  await host.post('/test/hardware?unplug=stick');
  await expect(page.locator('.toast', { hasText: 'SanDisk Ultra disconnected' })).toBeVisible();
  await expect(page.locator('#hardware-title')).toHaveText('Hardware');
  await expect(panel.locator('[data-id="disk5"]')).toHaveCount(0);

  // Nothing typed here went to the computer, and nothing runs once it's closed.
  await page.keyboard.press('Escape');
  await expect(panel).toBeHidden();
  await expect(page.locator('#btn-more')).toBeFocused();
  expect((await host.input('keydown')).events).toHaveLength(0);
  await expect.poll(() => watching(host)).toEqual([true, false]);
});

test('fits a phone', async ({ page, host }) => {
  await page.setViewportSize({ width: 390, height: 760 });
  await page.goto(host.url());
  await expectVideo(page);
  await pickMenuItem(page, 'btn-more', 'Hardware');
  const panel = page.locator('#hardware');
  await expect(panel.locator('.hw-problem')).toHaveCount(2);
  expect((await panel.boundingBox()).width).toBe(390);
  expect(await page.locator('#hardware-body').evaluate((e) => e.scrollWidth <= e.clientWidth)).toBe(true);
  if (process.env.GLASS_SHOTS) await page.screenshot({ path: `${process.env.GLASS_SHOTS}/web-phone.png` });
});

test('a guest gets nothing, even asking for it', async ({ browser, host }) => {
  const made = JSON.parse(host.cli('link', '--tailnet', '--json', '--for', '1h'));
  const guest = await (await browser.newContext()).newPage();
  // What this page's worker hears from the computer, and a way to ask it something.
  await guest.addInitScript(() => {
    window.heard = [];
    window.Worker = class extends Worker {
      constructor(...args) {
        super(...args);
        window.toWorker = (m) => this.postMessage(m);
        this.addEventListener('message', (e) => e.data?.type === 'control' && window.heard.push(e.data.msg));
      }
    };
  });
  await guest.goto(`${host.base}/#l=${made.url.match(/#l=([0-9a-f]{32})$/)[1]}`);
  await expectVideo(guest);
  const heard = (t) => guest.evaluate((t) => window.heard.filter((m) => m.t === t), t);
  expect((await heard('welcome'))[0].features.hardware).toBe(false);
  await toolbarClick(guest, 'btn-more');
  await expect(guest.locator('#more-menu-item-Stats')).toBeVisible();
  await expect(guest.locator('#more-panel [role^="menuitem"]', { hasText: 'Hardware' })).toHaveCount(0);
  await guest.keyboard.press('Escape');
  await guest.evaluate(() => window.toWorker({ type: 'control', msg: { t: 'hardware', on: true } }));
  await expect.poll(async () => (await heard('error')).map((m) => m.msg)).toContain("Only this computer's owner can do that.");
  expect(await heard('hardware')).toEqual([]);
  expect(await watching(host)).toEqual([]);
});
