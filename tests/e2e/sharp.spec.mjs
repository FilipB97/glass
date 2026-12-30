// Sharp text: the viewer asks for detail over motion; the host encodes its displays at
// full size with the stricter text policy, until it's turned off again.

import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Host, expectVideo, hudText, pickMenuItem, test, expect, toolbarClick } from './harness.mjs';

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
});

async function records(host) {
  return (await host.get('/test/records?kind=sharp')).records;
}

/** The decoded size of the first stream, from the HUD ("640×360"). */
async function size(page) {
  return (await hudText(page)).split('\n')[0].match(/(\d+)×(\d+)/)?.[0];
}

it('sharp text sends the display at full size, and auto sizing comes back after', async ({ browser, host }) => {
  // A small window: auto sizing sends the 640×360 test display at half size (the test
  // encoder scales by halves).
  const context = await browser.newContext({ viewport: { width: 300, height: 240 } });
  const page = await context.newPage();
  await page.goto(host.url());
  await page.keyboard.press('Control+Shift+H'); // stats, for the HUD size
  await expect.poll(() => size(page), { timeout: 15_000 }).toBe('320×180');

  await pickMenuItem(page, 'btn-displays', 'Sharp text');
  await expect.poll(() => records(host)).toEqual([{ on: true, full: false }]);
  await expect.poll(() => size(page), { timeout: 15_000 }).toBe('640×360');
  await expect.poll(async () => (await hudText(page)).split('\n')[0]).toContain('· sharp');
  expect(await page.evaluate(() => localStorage.getItem('glass.sharp'))).toBe('1');

  // It's this device's setting: a reload asks for it again.
  await page.reload();
  await expect.poll(() => records(host)).toEqual([{ on: true, full: false }, { on: false, full: false }, { on: true, full: false }]);

  await pickMenuItem(page, 'btn-displays', 'Sharp text');
  await expect.poll(() => records(host)).toHaveLength(4);
  expect((await records(host)).at(-1)).toEqual({ on: false, full: false });
  await expect.poll(() => size(page), { timeout: 15_000 }).toBe('320×180');
  await context.close();
});

it('a viewer who joins while it is on for someone else is told, and it is still their own choice', async ({ browser, host }) => {
  const line = async (page) => (await hudText(page)).split('\n')[0];
  const [first, second] = await Promise.all([1, 2].map(async () => (await browser.newContext()).newPage()));
  await first.goto(host.url());
  await expectVideo(first);
  await pickMenuItem(first, 'btn-displays', 'Sharp text');
  await expect.poll(() => records(host)).toEqual([{ on: true, full: false }]);

  await second.goto(host.url());
  await second.keyboard.press('Control+Shift+H');
  await expect.poll(() => line(second), { timeout: 15_000 }).toContain('· sharp');
  await toolbarClick(second, 'btn-displays');
  const item = second.locator('.panel[data-open] [role^="menuitem"]', { hasText: 'Sharp text' });
  await expect(item).toHaveAttribute('aria-checked', 'false');
  await expect(item).toContainText('for reading');

  // Theirs keeps it on once the first has gone.
  await item.click();
  await first.close();
  await second.waitForTimeout(1500);
  expect(await records(host)).toEqual([{ on: true, full: false }]);
  await pickMenuItem(second, 'btn-displays', 'Sharp text');
  await expect.poll(() => records(host)).toEqual([{ on: true, full: false }, { on: false, full: false }]);
});

it('a view-only guest cannot turn it on', async ({ browser, host }) => {
  const made = JSON.parse(host.cli('link', '--tailnet', '--json', '--view-only'));
  const code = made.url.match(/#l=([0-9a-f]{32})$/)[1];
  const page = await (await browser.newContext()).newPage();
  await page.goto(`${host.base}/#l=${code}`);
  await expectVideo(page);
  await toolbarClick(page, 'btn-displays');
  await expect(page.locator('.panel[data-open] [role^="menuitem"]', { hasText: 'Sharp text' })).toHaveCount(0);
  expect(await records(host)).toEqual([]);
});

// A Mac's own encoder and a browser that decodes it: GitHub has neither.
test('sharp text keeps the colour of every pixel, and goes back to H.264 for a recording', async ({ browser }) => {
  test.skip(process.platform !== 'darwin', 'needs a Mac to encode it');
  const host = await new Host({ env: { GLASS_TEST_HEVC: '1' } }).start();
  host.cli('config', 'recordings-dir', mkdtempSync(join(tmpdir(), 'glass-rec-')));
  try {
    const page = await (await browser.newContext()).newPage();
    await page.goto(host.url());
    await page.keyboard.press('Control+Shift+H');
    await expectVideo(page);
    // The test display's lines at the bottom left are a pixel wide each, red and blue.
    const apart = () => page.evaluate(() => {
      const from = document.querySelector('#screens canvas');
      const to = Object.assign(document.createElement('canvas'), { width: from.width, height: from.height }).getContext('2d');
      to.drawImage(from, 0, 0);
      const at = (x) => to.getImageData(x, from.height - 32, 1, 1).data;
      return Math.round((at(20)[0] - at(21)[0] + at(21)[2] - at(20)[2]) / 2); // of 190
    });
    const line = async () => (await hudText(page)).split('\n')[0];
    expect(await apart()).toBeLessThan(100);
    await pickMenuItem(page, 'btn-displays', 'Sharp text');
    await expect.poll(line, { timeout: 15_000 }).toMatch(/hvc1\.4\..* · 4:4:4/);
    await expect.poll(apart).toBeGreaterThan(170);
    expect(await records(host)).toEqual([{ on: true, full: true }]);

    // Recordings are H.264.
    await toolbarClick(page, 'btn-record');
    await expect.poll(line, { timeout: 15_000 }).toMatch(/avc1\..* · sharp/);
    await toolbarClick(page, 'btn-record');
    await expect.poll(line, { timeout: 15_000 }).toMatch(/hvc1\.4\..* · 4:4:4/);
  } finally {
    await host.stop();
  }
});
