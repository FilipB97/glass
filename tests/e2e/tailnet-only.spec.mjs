// `glass config tailnet-only on`: nothing lets a device in from outside the tailnet, however
// it's asked for, until it's turned off again.

import { Host, expect, test } from './harness.mjs';

const it = test.extend({
  host: async ({}, use) => {
    // Remote access has nobody to talk to: these tests only turn it on and off.
    const host = await new Host({ env: { GLASS_BASE: 'http://127.0.0.1:1' } }).start();
    await use(host);
    await host.stop();
  },
});

const REFUSED = /only reached over Tailscale/;
const remote = (host) => host.cli('remote', 'status');

it('every way in from outside is refused', async ({ host }) => {
  host.cli('config', 'tailnet-only', 'on');
  for (const args of [
    ['remote', 'on'],
    ['link', '--json'],
    ['link', '--agent', '--json'],
    ['agents', 'public', 'on'],
    ['support', '--test', '--no-window', '--json'],
  ]) {
    expect(() => host.cli(...args), args.join(' ')).toThrow(REFUSED);
  }
  expect(remote(host)).toMatch(/access is off/);
});

it('the console refuses it too', async ({ host }) => {
  host.cli('config', 'tailnet-only', 'on');
  const r = await fetch(`${host.base}/admin/api/settings`, {
    method: 'PUT',
    headers: { Authorization: `Bearer ${host.token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ key: 'remote', value: 'on' }),
  });
  expect(r.status).toBe(400);
  expect(await r.text()).toMatch(REFUSED);
});

it('links for the tailnet still work', async ({ host }) => {
  host.cli('config', 'tailnet-only', 'on');
  const { url } = JSON.parse(host.cli('link', '--tailnet', '--json'));
  expect(url).toContain('/#l=');
  expect(url).not.toContain('/app/');
});

it('turning it on closes remote access that was on, and off allows it again', async ({ host }) => {
  host.cli('remote', 'on');
  expect(remote(host)).toMatch(/access is on/);
  host.cli('config', 'tailnet-only', 'on');
  expect(remote(host)).toMatch(/access is off/);
  host.cli('config', 'tailnet-only', 'off');
  host.cli('remote', 'on');
  expect(remote(host)).toMatch(/access is on/);
});
