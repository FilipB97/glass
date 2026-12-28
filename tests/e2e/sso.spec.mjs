// Single sign-on (OpenID Connect) against a fake provider run by the test
// (oidc-provider.mjs).

import { createHash } from 'node:crypto';
import { Host, expectVideo, test, expect } from './harness.mjs';
import { fakeProvider } from './oidc-provider.mjs';

async function ssoHost(provider) {
  const host = new Host();
  host.cli('config', 'oidc-issuer', provider.issuer);
  host.cli('config', 'oidc-client-id', 'glass-test');
  host.cli('config', 'oidc-client-secret', 'shh');
  host.cli('config', 'oidc-allow', 'ana@example.com,@corp.example');
  return host.start();
}

test('signs in with SSO and gets a pass that survives a reload', async ({ browser }) => {
  const provider = await fakeProvider({ email: 'bob@corp.example' });
  const host = await ssoHost(provider);
  try {
    expect(host.cli('config', 'oidc-client-secret').trim()).toBe('(set)');
    const page = await (await browser.newContext()).newPage();
    await page.goto(host.url({ token: false }));
    await expect(page.locator('#auth')).toBeVisible();
    await page.locator('#sso').click();
    await expectVideo(page);
    expect(page.url()).not.toContain('#p=');
    expect(provider.tokenRequests[0]).toMatchObject({ grant_type: 'authorization_code', client_id: 'glass-test' });
    await page.reload();
    await expectVideo(page);
    const { passes } = JSON.parse(host.cli('link', '--list', '--json'));
    expect(passes.map((p) => p.device)).toEqual(['bob@corp.example']);
    const log = JSON.parse(host.cli('log', '--json')).connections;
    expect(log.some((e) => e.how === 'sso' && e.detail === 'sso bob@corp.example')).toBe(true);
  } finally {
    await host.stop();
    await provider.close();
  }
});

test('an app gets a code only it can trade for a pass, once', async () => {
  const provider = await fakeProvider({ email: 'bob@corp.example' });
  const host = await ssoHost(provider);
  const go = (url, cookie) => fetch(url, { redirect: 'manual', headers: cookie ? { cookie } : {} });
  const verifier = 'a-secret-the-app-keeps';
  const signIn = async () => {
    const start = await go(`${host.base}/sso/start?app=${createHash('sha256').update(verifier).digest('base64url')}`);
    const cookie = start.headers.get('set-cookie').split(';')[0];
    const provided = await go(start.headers.get('location'));
    const done = await go(provided.headers.get('location'), cookie);
    expect(done.status).toBe(302);
    const to = new URL(done.headers.get('location'));
    expect(`${to.protocol}//${to.host}`).toBe('web+glass://sso');
    expect([...to.searchParams.keys()]).toEqual(['code']);
    return to.searchParams.get('code');
  };
  const trade = (code, by) =>
    fetch(`${host.base}/sso/app`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ code, verifier: by }) });
  try {
    expect((await host.get('/config.json')).ssoApp).toBe(true);
    const stolen = await signIn();
    expect((await trade(stolen, 'a guess')).status).toBe(403);
    expect((await trade(stolen, verifier)).status).toBe(403);
    const code = await signIn();
    const got = await trade(code, verifier);
    expect(got.status).toBe(200);
    expect((await got.json()).pass).toBeTruthy();
    expect((await trade(code, verifier)).status).toBe(403);
    expect(JSON.parse(host.cli('link', '--list', '--json')).passes.map((p) => p.device)).toEqual(['bob@corp.example']);
    expect((await go(`${host.base}/sso/start?app=short`)).status).toBe(400);
  } finally {
    await host.stop();
    await provider.close();
  }
});

test('refuses an account that is not on the allow-list', async ({ browser }) => {
  const provider = await fakeProvider({ email: 'mallory@example.com' });
  const host = await ssoHost(provider);
  try {
    const page = await (await browser.newContext()).newPage();
    await page.goto(`${host.base}/sso/start`);
    await expect(page.locator('body')).toContainText("isn't allowed");
    expect(JSON.parse(host.cli('link', '--list', '--json')).passes).toEqual([]);
    // A callback without the flow cookie (a forged or replayed redirect) gets nowhere.
    const r = await fetch(`${host.base}/sso/callback?code=abc&state=def`);
    expect(r.status).toBe(403);
  } finally {
    await host.stop();
    await provider.close();
  }
});

test('the sign-in screen offers no SSO when it is not set up', async ({ page }) => {
  const host = await new Host().start();
  try {
    await page.goto(host.url({ token: false }));
    await expect(page.locator('#auth')).toBeVisible();
    await expect(page.locator('#sso')).toBeHidden();
    expect((await fetch(`${host.base}/sso/start`)).status).toBe(404);
  } finally {
    await host.stop();
  }
});
