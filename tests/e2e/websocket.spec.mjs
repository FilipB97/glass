// A browser whose WebTransport never opens (Safari on an iPhone, from its second page on)
// connects over a WebSocket instead. The page is pointed at a UDP port that never answers,
// which hangs WebTransport the same way.

import { createSocket } from 'node:dgram';
import { createServer, connect } from 'node:net';
import { request } from 'node:http';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Host, expect, expectVideo, freePort, stats, test, toolbarClick } from './harness.mjs';

const OWNER = 'owner@example.com';

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
  /** Makes WebTransport hang on this page. */
  hang: async ({ page }, use) => {
    const socket = createSocket('udp4');
    const port = await freePort('udp');
    await new Promise((r) => socket.bind(port, '0.0.0.0', r));
    await page.addInitScript((p) => localStorage.setItem('glass.wtPort', String(p)), port);
    await use(port);
    socket.close();
  },
});

const overSocket = (host) => host.clientLog('connecting over WebSocket').length;

it('shows the picture within 3 s, on every load', async ({ page, host, hang }) => {
  for (let i = 1; i <= 3; i++) {
    const start = Date.now();
    await (i === 1 ? page.goto(host.url()) : page.reload());
    await expectVideo(page);
    expect(Date.now() - start, `load ${i}`).toBeLessThan(3000);
    await expect.poll(() => overSocket(host)).toBe(i);
  }
});

it('a WebTransport that works is left alone', async ({ page, host }) => {
  await page.goto(host.url());
  await expectVideo(page);
  await page.waitForTimeout(1500);
  expect(overSocket(host)).toBe(0);
});

it('mouse, keyboard, clipboard, files and sound work over it', async ({ page, host, hang }) => {
  await page.goto(host.url());
  await expectVideo(page);
  await host.clearInput();

  const box = await page.locator('#screens canvas').first().boundingBox();
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  await expect.poll(async () => (await host.input()).events.length).toBeGreaterThan(1);
  await host.clearInput();
  await page.keyboard.press('a');
  await expect.poll(async () => (await host.input()).events.length).toBeGreaterThan(1);

  await host.post('/test/clipboard', 'copied on the host');
  await expect.poll(() => host.clientLog('mac clipboard changed').length).toBeGreaterThan(0);
  await page.evaluate(() => {
    const data = new DataTransfer();
    data.setData('text/plain', 'pasted from the client');
    document.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
  });
  await expect.poll(() => host.get('/test/clipboard')).toBe('pasted from the client');

  // Bigger than any one message, so it's cut up and put together again.
  const file = Buffer.alloc(3_000_000, (i) => i % 251);
  await page.locator('#file-input').setInputFiles({ name: 'big.bin', mimeType: 'application/octet-stream', buffer: file });
  const saved = join(host.dir, 'downloads', 'big.bin');
  await expect.poll(() => existsSync(saved) && readFileSync(saved).equals(file), { timeout: 15_000 }).toBe(true);

  await toolbarClick(page, 'btn-audio');
  await expect.poll(async () => (await stats(page)).audioPackets, { timeout: 10_000 }).toBeGreaterThan(75);
  await expect.poll(() => overSocket(host)).toBe(1);
});

it("the owner's own device needs no token over it; anyone else is asked", async ({ page, hang }) => {
  for (const [login, asked] of [[OWNER, false], ['friend@example.com', true]]) {
    const host = await new Host({ env: { GLASS_TEST_TAILNET_LOGIN: login, GLASS_TEST_TAILNET_OWNER: OWNER } }).start();
    try {
      await page.goto(host.url({ token: false }));
      if (asked) await expect(page.locator('#auth')).toBeVisible();
      else await expectVideo(page);
      await expect.poll(() => overSocket(host)).toBeGreaterThan(0);
    } finally {
      await host.stop();
    }
  }
});

/** The status a WebSocket handshake from a page at `origin` gets. */
function handshake(host, origin, { query = '', headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const req = request(`${host.base}/ws${query}`, {
      headers: {
        Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==', Origin: origin, ...headers,
      },
    });
    req.on('response', (r) => { r.resume(); resolve(r.statusCode); });
    req.on('upgrade', (r, socket) => { socket.destroy(); resolve(r.statusCode); });
    req.on('error', reject);
    req.end();
  });
}

it("another site's page can't open it", async ({ host }) => {
  expect(await handshake(host, host.base)).toBe(101);
  expect(await handshake(host, 'https://attacker.example')).toBe(403);
});

it("neither the page nor a header can say who the viewer is", async ({ host }) => {
  const claimed = '100.64.0.7';
  const status = await handshake(host, host.base, {
    query: `?ip=${claimed}&port=5000&peer=${claimed}&k=guess`,
    headers: { 'X-Forwarded-For': claimed, 'X-Real-IP': claimed, Forwarded: `for=${claimed}` },
  });
  expect(status).toBe(101);
  const log = () => readFileSync(join(host.dir, 'logs', 'host.log'), 'utf8');
  await expect.poll(log).toMatch(/client connected: (127\.0\.0\.1|\[::1\]):/);
  expect(log()).not.toContain(claimed);
});

it("allow-from can't be got around through a proxy on this computer", async ({ page, host }) => {
  host.cli('config', 'allow-from', '100.64.0.0/10');
  // What comes through one (`tailscale serve`) seems to be this computer, as these do.
  await expect.poll(() => handshake(host, host.base)).toBe(403);
  // This computer itself still gets in, over WebTransport.
  await page.goto(host.url());
  await expectVideo(page);
  expect(overSocket(host)).toBe(0);
});

/** A link in front of the host that can be slowed down (bytes a second to the browser). */
async function slowLink(host) {
  const link = { rate: Infinity, port: await freePort('tcp') };
  const server = createServer((browser) => {
    const upstream = connect(host.http, '127.0.0.1');
    browser.pipe(upstream);
    upstream.on('data', (chunk) => {
      browser.write(chunk);
      if (link.rate === Infinity) return;
      upstream.pause();
      setTimeout(() => upstream.resume(), (chunk.length / link.rate) * 1000);
    });
    for (const [a, b] of [[browser, upstream], [upstream, browser]]) {
      a.on('error', () => b.destroy());
      a.on('close', () => b.destroy());
    }
  });
  await new Promise((r) => server.listen(link.port, r));
  link.close = () => server.close();
  return link;
}

it('a link that was too slow for a while catches up instead of falling behind', async ({ page, host, hang }) => {
  const link = await slowLink(host);
  try {
    await page.goto(`http://localhost:${link.port}/#t=${host.token}`);
    await expectVideo(page);
    link.rate = 20_000;
    await page.waitForTimeout(5000);
    link.rate = Infinity;
    await expect.poll(async () => (await stats(page)).fps, { timeout: 8000 }).toBeGreaterThan(15);
    await expect.poll(async () => (await stats(page)).latency, { timeout: 5000 }).toBeLessThan(300);
  } finally {
    link.close();
  }
});
