// A look at the screen without a session, for an app's list of computers: one small picture
// for the owner's own devices, nothing for anyone else.

import { Host, test, expect } from './harness.mjs';

const it = test.extend({
  host: async ({}, use) => {
    const host = await new Host().start();
    await use(host);
    await host.stop();
  },
});

/** Says one hello and returns the first answer. */
function ask(page, host, hello) {
  return page.evaluate(
    async ({ wt, hello }) => {
      const config = await fetch('/config.json').then((r) => r.json());
      const t = new WebTransport(`https://localhost:${wt}/`, {
        serverCertificateHashes: [{ algorithm: 'sha-256', value: new Uint8Array(config.certHash) }],
      });
      await t.ready;
      const { readable, writable } = await t.createBidirectionalStream();
      const body = new TextEncoder().encode(JSON.stringify({ t: 'hello', ...hello }));
      const frame = new Uint8Array(4 + body.length);
      new DataView(frame.buffer).setUint32(0, body.length, true);
      frame.set(body, 4);
      await writable.getWriter().write(frame);
      const reader = readable.getReader();
      let got = new Uint8Array();
      while (got.length < 4 || got.length < 4 + new DataView(got.buffer).getUint32(0, true)) {
        const { value, done } = await reader.read();
        if (done) break;
        const more = new Uint8Array(got.length + value.length);
        more.set(got);
        more.set(value, got.length);
        got = more;
      }
      t.close();
      return JSON.parse(new TextDecoder().decode(got.slice(4, 4 + new DataView(got.buffer).getUint32(0, true))));
    },
    { wt: host.wt, hello },
  );
}

it('gives the owner one picture, and not the same one twice', async ({ page, host }) => {
  await page.goto(`${host.base}/config.json`);
  expect((await page.evaluate(() => fetch('/config.json').then((r) => r.json()))).peek).toBe(true);
  const first = await ask(page, host, { token: host.token, peek: { picture: true } });
  expect(first).toMatchObject({ t: 'peek', no: false });
  expect(first.jpeg.startsWith('/9j/')).toBe(true);
  expect(first.stats.memoryTotal).toBeGreaterThan(first.stats.memoryUsed);
  expect(first.stats.system).toBeTruthy();
  const again = await ask(page, host, { token: host.token, peek: { have: first.hash, picture: true } });
  expect(again.hash).toBe(first.hash);
  expect(again.jpeg).toBeUndefined();
  // Only the numbers.
  const numbers = await ask(page, host, { token: host.token, peek: {} });
  expect(numbers.stats.cpu).toBeGreaterThanOrEqual(0);
  expect(numbers.jpeg).toBeUndefined();
});

it('gives nothing to a guest, a wrong token, or anyone when each connection is asked about', async ({ page, host }) => {
  await page.goto(`${host.base}/config.json`);
  const link = JSON.parse(host.cli('link', '--tailnet', '--json', '--for', '1h')).url.split('#l=')[1];
  const { pass } = await ask(page, host, { link });
  expect(pass).toBeTruthy();
  expect(await ask(page, host, { pass, peek: { picture: true } })).toEqual({ t: 'peek', no: true });
  expect(await ask(page, host, { token: 'wrong', peek: { picture: true } })).toMatchObject({ t: 'error', msg: 'unauthorized' });
  host.cli('config', 'ask-everyone', 'on');
  expect(await ask(page, host, { token: host.token, peek: { picture: true } })).toEqual({ t: 'peek', no: true });
});
