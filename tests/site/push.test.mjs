// The relay for the iPhone app's notifications (site/src/push.js), under wrangler dev, with an
// Apple of its own: what it hands on, whom it takes messages from, and what it says when a phone
// is gone.
import { test, before, after, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { generateKeyPairSync, verify } from 'node:crypto';
import { mkdtempSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const SITE = resolve(import.meta.dirname, '../../site');
// (Another port when something is already on this one: it would answer in this Worker's place.)
const PORT = Number(process.env.SITE_TEST_PORT ?? 8792);
const BASE = `http://localhost:${PORT}`;
const TOKEN = 'ab'.repeat(32);
const apns = generateKeyPairSync('ec', { namedCurve: 'P-256' });
let wrangler;
let apple;
let output = '';
/** What reached Apple, and what it says next. */
let sent = [];
let says = [];

before(async () => {
  apple = createServer(async (req, res) => {
    let body = '';
    for await (const part of req) body += part;
    sent.push({ path: req.url, headers: req.headers, body, json: JSON.parse(body) });
    const [status, reason] = says.shift() ?? [200];
    res.writeHead(status, { 'content-type': 'application/json' }).end(reason ? JSON.stringify({ reason }) : '');
  });
  await new Promise((r) => apple.listen(0, '127.0.0.1', r));
  const persist = mkdtempSync(join(tmpdir(), 'glass-site-'));
  execFileSync('node', ['build.mjs'], { cwd: SITE, stdio: 'pipe' });
  const vars = {
    VISITOR_SALT: 'test',
    APNS_URL: `http://127.0.0.1:${apple.address().port}`,
    // As one line: `wrangler secret put` keeps the lines, a .env file may not.
    APNS_KEY: apns.privateKey.export({ type: 'pkcs8', format: 'pem' }).replaceAll('\n', ''),
    APNS_KEY_ID: 'KEY1234567',
    PUSH_SECRET: 'test-push-secret',
    OFFLINE_AFTER_MS: '2000',
  };
  wrangler = spawn(
    'npx',
    ['wrangler', 'dev', '--port', String(PORT), '--local-upstream', `localhost:${PORT}`, '--persist-to', persist, ...Object.entries(vars).flatMap(([k, v]) => ['--var', `${k}:${v}`])],
    { cwd: SITE, stdio: ['ignore', 'pipe', 'pipe'], detached: true },
  );
  for (const s of [wrangler.stdout, wrangler.stderr]) s.on('data', (d) => (output += d));
  for (let i = 0; i < 120; i++) {
    try {
      if ((await fetch(`${BASE}/llms.txt`)).ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 500));
  }
  throw new Error(`wrangler dev did not start\n${output}`);
});

after(() => {
  process.kill(-wrangler.pid);
  apple.close();
});

beforeEach(() => ([sent, says] = [[], []]));

const b64 = (data) => Buffer.from(data).toString('base64url');

/** A computer: signs as push.rs does. */
class Computer {
  static async make() {
    const c = new Computer();
    c.pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
    c.key = b64(await crypto.subtle.exportKey('raw', c.pair.publicKey));
    return c;
  }
  async sign({ aud = BASE, exp = Math.floor(Date.now() / 1000) + 12 * 3600 } = {}) {
    const unsigned = `${b64('{"typ":"JWT","alg":"ES256"}')}.${b64(JSON.stringify({ aud, exp, sub: 'https://glassdesk.dev' }))}`;
    const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, this.pair.privateKey, Buffer.from(unsigned));
    return `vapid t=${unsigned}.${b64(sig)}, k=${this.key}`;
  }
  async send(to, { message = crypto.getRandomValues(new Uint8Array(300)), headers = {}, ...claims } = {}) {
    return fetch(`${BASE}/api/push?to=${to}`, {
      method: 'POST',
      headers: { authorization: await this.sign(claims), 'content-encoding': 'aes128gcm', 'content-type': 'application/octet-stream', ttl: '43200', urgency: 'high', ...headers },
      body: message,
    });
  }
}

const ask = (body) => fetch(`${BASE}/api/push/address`, { method: 'POST', body: JSON.stringify(body) });
const address = async (computer, token = TOKEN, sandbox = false) => (await (await ask({ token, sandbox, key: computer.key })).json()).to;

test('hands a message to Apple as it came, for the phone it is for', async () => {
  const mac = await Computer.make();
  const to = await address(mac);
  assert.ok(!Buffer.from(to, 'base64url').toString('hex').includes(TOKEN), 'a computer never learns the token');
  const message = crypto.getRandomValues(new Uint8Array(500));
  assert.equal((await mac.send(to, { message })).status, 201);
  const [{ path, headers, json }] = sent;
  assert.equal(path, `/3/device/${TOKEN}`);
  assert.equal(headers['apns-topic'], 'dev.glassdesk.app');
  assert.equal(headers['apns-push-type'], 'alert');
  assert.equal(headers['apns-priority'], '10');
  assert.ok(Math.abs(headers['apns-expiration'] - Date.now() / 1000 - 43200) < 30);
  assert.deepEqual(Buffer.from(json.m, 'base64url'), Buffer.from(message));
  assert.equal(json.aps['mutable-content'], 1);
  // Apple's check of who's asking.
  const [head, claims, signature] = headers.authorization.replace('bearer ', '').split('.');
  assert.deepEqual(JSON.parse(Buffer.from(head, 'base64url')), { alg: 'ES256', kid: 'KEY1234567' });
  const { iss, iat } = JSON.parse(Buffer.from(claims, 'base64url'));
  assert.equal(iss, 'CDCFVD58KG');
  assert.ok(iat <= Date.now() / 1000 && iat > Date.now() / 1000 - 3600);
  assert.ok(verify('sha256', Buffer.from(`${head}.${claims}`), { key: apns.publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(signature, 'base64url')));
});

test('an address stays the same for a phone and a computer, and is another for any other', async () => {
  const [mac, pc] = [await Computer.make(), await Computer.make()];
  const to = await address(mac);
  assert.equal(await address(mac), to);
  assert.notEqual(await address(pc), to);
  assert.notEqual(await address(mac, 'cd'.repeat(32)), to);
  assert.notEqual(await address(mac, TOKEN, true), to);
});

test('only the computer it was made for may use an address, for this site, now', async () => {
  const [mac, other] = [await Computer.make(), await Computer.make()];
  const to = await address(mac);
  const now = Math.floor(Date.now() / 1000);
  assert.equal((await other.send(to)).status, 403);
  assert.equal((await mac.send(to, { aud: 'https://fcm.googleapis.com' })).status, 403);
  assert.equal((await mac.send(to, { exp: now - 3600 })).status, 403);
  assert.equal((await mac.send(to, { exp: now + 90 * 86400 })).status, 403);
  assert.equal((await mac.send(to, { headers: { authorization: '' } })).status, 403);
  // Another's signature with this one's key.
  const mixed = (await other.sign()).replace(/k=.*/, `k=${mac.key}`);
  assert.equal((await mac.send(to, { headers: { authorization: mixed } })).status, 403);
  assert.equal(sent.length, 0);
});

test('an address that was never given out is gone', async () => {
  const mac = await Computer.make();
  const to = await address(mac);
  const changed = to.slice(0, 40) + (to[40] === 'A' ? 'B' : 'A') + to.slice(41);
  for (const bad of ['', 'x', TOKEN, '%25%25', changed, 'A'.repeat(4000)]) assert.equal((await mac.send(bad)).status, 404, bad);
  assert.equal(sent.length, 0);
});

test('a message fits in one of Apple’s, or is refused', async () => {
  const mac = await Computer.make();
  const to = await address(mac);
  assert.equal((await mac.send(to, { message: new Uint8Array(2880) })).status, 201);
  assert.ok(Buffer.byteLength(sent[0].body) <= 4096, `${Buffer.byteLength(sent[0].body)} bytes`);
  assert.equal((await mac.send(to, { message: new Uint8Array(2881) })).status, 413);
  assert.equal((await mac.send(to, { message: new Uint8Array(20) })).status, 400);
  assert.equal((await mac.send(to, { headers: { 'content-encoding': 'aesgcm' } })).status, 415);
  assert.equal(sent.length, 1);
});

test('what Apple says reaches the computer: gone, slow down, or not now', async () => {
  const mac = await Computer.make();
  const to = await address(mac);
  for (const [apple, ours] of [
    [[410, 'Unregistered'], 410],
    [[400, 'BadDeviceToken'], 410],
    [[429, 'TooManyRequests'], 429],
    [[403, 'InvalidProviderToken'], 502],
    // This site's mistake, not the phone's: it isn't forgotten for it.
    [[400, 'DeviceTokenNotForTopic'], 502],
    [[503, 'ServiceUnavailable'], 502],
  ]) {
    says = [apple];
    assert.equal((await mac.send(to)).status, ours, apple[1]);
  }
  sent = [];
  says = [[403, 'ExpiredProviderToken']];
  assert.equal((await mac.send(to)).status, 201, 'asked again with a new one');
  assert.notEqual(sent[0].headers.authorization, sent[1].headers.authorization);
});

test('addresses are only for tokens and keys', async () => {
  const mac = await Computer.make();
  for (const bad of [{}, { token: 'zz', key: mac.key }, { token: '../../x', key: mac.key }, { token: TOKEN }, { token: TOKEN, key: 'AAAA' }, null]) assert.equal((await ask(bad)).status, 400, JSON.stringify(bad));
  assert.equal((await ask({ token: TOKEN, key: mac.key, more: 'x'.repeat(2000) })).status, 400);
  assert.equal((await fetch(`${BASE}/api/push`)).status, 405);
});

test('a phone hears from a computer so many times a minute', async () => {
  const [mac, pc] = [await Computer.make(), await Computer.make()];
  const to = await address(mac);
  const all = [];
  for (let i = 0; i < 35; i++) all.push((await mac.send(to)).status);
  assert.ok(all.includes(201) && all.at(-1) === 429, all.join(' '));
  // Another computer's are counted apart.
  assert.equal((await pc.send(await address(pc))).status, 201);
});

/** A computer's connection to the site, signed in (remote.rs). */
async function connected() {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const raw = await crypto.subtle.exportKey('raw', pair.publicKey);
  const id = b64(new Uint8Array(await crypto.subtle.digest('SHA-256', raw)).slice(0, 16));
  const open = async () => {
    const ws = new WebSocket(`ws://localhost:${PORT}/signal/host/${id}`);
    await new Promise((ready, failed) => {
      ws.addEventListener('error', failed);
      ws.addEventListener('message', async ({ data }) => {
        if (data === 'pong') return;
        const m = JSON.parse(data);
        if (m.t === 'challenge') {
          const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, pair.privateKey, Buffer.from(`glass-signal-v1\n${m.nonce}`));
          ws.send(JSON.stringify({ t: 'auth', key: b64(raw), sig: b64(sig) }));
        }
        if (m.t === 'ready') ready();
      });
    });
    return ws;
  };
  return open;
}
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const note = async (mac, to, body = crypto.getRandomValues(new Uint8Array(300))) => ({ to, auth: await mac.sign(), body: b64(body) });
const leave = (ws, notes) => ws.send(JSON.stringify({ t: 'whenOffline', notes }));
const arrived = async (n) => {
  for (let i = 0; i < 80 && sent.length < n; i++) await wait(100);
  return sent.length;
};

test('a computer that goes away is told of once, with the note it left', async () => {
  const mac = await Computer.make();
  const open = await connected();
  const body = crypto.getRandomValues(new Uint8Array(300));
  let ws = await open();
  leave(ws, [await note(mac, await address(mac), body)]);
  // Still there, as far as its heartbeat says.
  const beat = setInterval(() => ws.send('ping'), 300);
  await wait(5000);
  assert.equal(sent.length, 0);
  clearInterval(beat);
  ws.close();
  // Back before anyone would miss it: an update, another network.
  await wait(500);
  ws = await open();
  const again = setInterval(() => ws.send('ping'), 300);
  await wait(4000);
  assert.equal(sent.length, 0);
  clearInterval(again);
  ws.close();
  assert.equal(await arrived(1), 1);
  assert.deepEqual(Buffer.from(sent[0].json.m, 'base64url'), Buffer.from(body));
  await wait(3000);
  assert.equal(sent.length, 1, 'once');
});

test('one whose power went, with its connection left open, too', async () => {
  const mac = await Computer.make();
  const ws = await (await connected())();
  leave(ws, [await note(mac, await address(mac))]);
  assert.equal(await arrived(1), 1);
  ws.close();
});

test('nothing goes out once it took its note back, or for a phone that isn’t its own', async () => {
  const [mac, other] = [await Computer.make(), await Computer.make()];
  const one = await (await connected())();
  leave(one, [await note(mac, await address(mac))]);
  await wait(200);
  leave(one, []);
  await wait(200);
  one.close();
  const two = await (await connected())();
  leave(two, [await note(mac, await address(other)), { to: 'x' }, null, { to: 1, auth: 2, body: 3 }]);
  await wait(200);
  two.close();
  await wait(4500);
  assert.equal(sent.length, 0);
});

test('it is tried again when Apple can’t take it, and not for ever', async () => {
  const mac = await Computer.make();
  const ws = await (await connected())();
  leave(ws, [await note(mac, await address(mac)), await note(mac, await address(mac, 'cd'.repeat(32)))]);
  await wait(200);
  says = [[503, 'ServiceUnavailable']];
  ws.close();
  assert.equal(await arrived(2), 2);
  assert.equal(await arrived(3), 3);
  assert.equal(sent[2].path, sent[0].path, 'only the one that failed');
  await wait(3000);
  assert.equal(sent.length, 3);
});

test('nothing about a phone or a computer is printed', () => {
  assert.doesNotMatch(output, new RegExp(`${TOKEN}|vapid|test-push-secret`));
});
