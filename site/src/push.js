// Notifications for the iPhone and iPad app. Apple takes them only from whoever holds Glass's
// key, which can't be on people's computers: a computer sends its message here as it would to
// any browser's push service (Web Push, crates/glass-host/src/push.rs), and this hands it on.
//
// What this can know. The message is encrypted by the computer for a key only that phone has
// (RFC 8291); the phone opens it itself. Nothing is logged, and nothing
// stored, but for the one note a computer may leave for when it goes offline (src/introducer.js),
// encrypted like the rest. Where a message goes is in
// its address, sealed with this site's secret, in the query, which the logs leave out
// (redact_query_string in wrangler.jsonc). Don't console.log here.
//
// Who may send to a phone. Only the computer it asked to hear from: the phone names that
// computer's public key when it gets an address, the key is sealed into the address, and each
// message is signed with it (RFC 8292). A computer never learns the phone's token, which is the
// same for all of them, and an address that leaks is no use without the computer's key. Someone
// with a token could get an address for their own key, so a token is never given out; the worst
// they could do is the plain "Open Glass" below, at the pace allowed.
//
// How much. A message fits in one of Apple's (4 KB). Each phone hears from each computer at most
// PUSH_PER_PHONE times a minute, and an address on the internet may ask PUSH_PER_SENDER times;
// Cloudflare counts those in memory for the minute. Apple says when a phone is gone (the app was
// deleted, or its token changed): so does this, and the computer forgets it.
//
// Secrets: APNS_KEY (the .p8 file), APNS_KEY_ID, PUSH_SECRET (`openssl rand -hex 32`). Without
// them this is off. A new PUSH_SECRET ends every address; phones get new ones as they connect.

import { fromB64url, toB64url } from './introducer.js';

const TOPIC = 'dev.glassdesk.app';
const TEAM = 'CDCFVD58KG';
/** Of the encrypted message: with the rest around it, base64 of this is just under Apple's 4096 bytes. */
export const MAX_MESSAGE = 2880;
const MAX_TTL_S = 86_400;
/** Apple wants a key's token used for 20 to 60 minutes. */
const TOKEN_S = 1800;

const text = new TextEncoder();
const answer = (status, error) => new Response(error ? JSON.stringify({ error }) : null, { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });

/** /api/push, or null for any other path. */
export async function push(request, env, url) {
  if (url.pathname !== '/api/push' && url.pathname !== '/api/push/address') return null;
  if (request.method !== 'POST') return answer(405, 'method not allowed');
  if (!env.APNS_KEY || !env.APNS_KEY_ID || !env.PUSH_SECRET) return answer(503, 'notifications for the app are not set up here');
  const from = request.headers.get('cf-connecting-ip') ?? '';
  if (!(await allowed(env.PUSH_PER_SENDER, from))) return answer(429, 'too many');
  try {
    return url.pathname === '/api/push' ? await send(request, env, url) : await address(request, env);
  } catch {
    // (Not what went wrong: an uncaught error would be logged with its request.)
    return answer(502, 'it did not go through');
  }
}

/** The app: `{token, sandbox, key}` → `{to}`, where that computer may send (`/api/push?to=`). */
async function address(request, env) {
  const body = await small(request, 1024);
  let ask;
  try {
    ask = JSON.parse(new TextDecoder().decode(body));
  } catch {
    return answer(400, 'expected JSON');
  }
  const { token, sandbox, key } = ask ?? {};
  if (!/^([0-9a-f]{2}){32,100}$/.test(token ?? '')) return answer(400, 'not a device token');
  const point = bytes(key);
  if (point?.length !== 65 || point[0] !== 4) return answer(400, 'not a public key');
  return Response.json({ to: await seal(env, token, sandbox === true, await sha256(point)) }, { headers: { 'cache-control': 'no-store' } });
}

/** A computer: one encrypted message for the phone at `to`. */
export async function send(request, env, url) {
  const to = await open(env, url.searchParams.get('to') ?? '');
  // Gone, as far as a computer is concerned: it forgets it, and the app gets another.
  if (!to) return answer(404, 'no such address');
  if (!(await signed(request.headers.get('authorization') ?? '', to.key, url.origin))) return answer(403, 'not signed by the computer this address is for');
  if (request.headers.get('content-encoding') !== 'aes128gcm') return answer(415, 'expected an aes128gcm message');
  const message = await small(request, MAX_MESSAGE);
  if (!message) return answer(413, 'too long');
  if (message.length < 103) return answer(400, 'not a message');
  if (!(await allowed(env.PUSH_PER_PHONE, toB64url(await sha256(text.encode(url.searchParams.get('to'))))))) return answer(429, 'too many');

  const ttl = Math.min(MAX_TTL_S, Math.max(0, Number.parseInt(request.headers.get('ttl') ?? '0', 10) || 0));
  const init = {
    method: 'POST',
    headers: {
      'apns-topic': env.APNS_TOPIC || TOPIC,
      'apns-push-type': 'alert',
      'apns-priority': request.headers.get('urgency') === 'high' ? '10' : '5',
      'apns-expiration': String(ttl && Math.floor(Date.now() / 1000) + ttl),
    },
    body: JSON.stringify(notification(message)),
  };
  // (APNS_URL: tests have an Apple of their own.)
  const apple = env.APNS_URL || (to.sandbox ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com');
  for (let again = false; ; again = true) {
    init.headers.authorization = `bearer ${await appleToken(env, again)}`;
    const res = await fetch(`${apple}/3/device/${to.token}`, init);
    if (res.ok) return answer(201);
    const { reason } = await res.json().catch(() => ({}));
    if (reason === 'ExpiredProviderToken' && !again) continue;
    if (res.status === 410 || ['BadDeviceToken', 'Unregistered'].includes(reason)) return answer(410, 'gone');
    if (res.status === 413) return answer(413, 'too long');
    if (res.status === 429) return answer(429, 'too many');
    // Apple's own word for it ("InvalidProviderToken"), for whoever runs this site.
    return answer(502, `Apple: ${/^\w{1,60}$/.test(reason ?? '') ? reason : res.status}`);
  }
}

/** What Apple gets: what to show if the phone can't open the message, and the message. */
export function notification(message) {
  return { aps: { alert: { title: 'Glass', body: 'Open Glass to see what’s new.' }, sound: 'default', 'mutable-content': 1 }, m: toB64url(message) };
}

/** False: too often. Counted nowhere (a site of one's own without the binding): allowed. */
async function allowed(limit, key) {
  return !limit || (await limit.limit({ key })).success;
}

/** The body if it's no longer than `max`, else null; what's over is never read. */
async function small(request, max) {
  const parts = [];
  let size = 0;
  for await (const part of request.body ?? []) {
    size += part.length;
    if (size > max) return null;
    parts.push(part);
  }
  const all = new Uint8Array(size);
  let at = 0;
  for (const part of parts) {
    all.set(part, at);
    at += part.length;
  }
  return all;
}

function bytes(b64) {
  try {
    return typeof b64 === 'string' ? fromB64url(b64) : null;
  } catch {
    return null;
  }
}

const sha256 = async (data) => new Uint8Array(await crypto.subtle.digest('SHA-256', data));

// ---- Addresses ----

/** The site's secret as a key for one use. */
async function secret(env, what, algorithm, uses) {
  const digest = await sha256(text.encode(`glass-push-${what}\n${env.PUSH_SECRET}`));
  return crypto.subtle.importKey('raw', digest, algorithm, false, uses);
}

/**
 * The phone's token, which of Apple's two services knows it, and the computer's key, sealed.
 * The same for the same three (the nonce comes from them), so asking again replaces nothing.
 */
async function seal(env, token, sandbox, keyHash) {
  const plain = new Uint8Array(33 + token.length / 2);
  plain[0] = sandbox ? 1 : 0;
  plain.set(keyHash, 1);
  plain.set(token.match(/../g).map((h) => Number.parseInt(h, 16)), 33);
  const nonce = new Uint8Array(await crypto.subtle.sign('HMAC', await secret(env, 'nonce', { name: 'HMAC', hash: 'SHA-256' }, ['sign']), plain)).slice(0, 12);
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, await secret(env, 'seal', 'AES-GCM', ['encrypt']), plain));
  const out = new Uint8Array(12 + sealed.length);
  out.set(nonce);
  out.set(sealed, 12);
  return toB64url(out);
}

async function open(env, to) {
  const all = to.length <= 256 ? bytes(to) : null;
  if (!all || all.length < 12 + 33 + 16) return null;
  try {
    const plain = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: all.slice(0, 12) }, await secret(env, 'seal', 'AES-GCM', ['decrypt']), all.slice(12)));
    return { sandbox: plain[0] === 1, key: toB64url(plain.slice(1, 33)), token: [...plain.slice(33)].map((b) => b.toString(16).padStart(2, '0')).join('') };
  } catch {
    return null;
  }
}

/** `vapid t=<JWT>, k=<public key>`: by the key with this hash, for this site, and not from long ago. */
async function signed(authorization, keyHash, origin) {
  const m = /^vapid t=([\w-]+)\.([\w-]+)\.([\w-]+), ?k=([\w-]+)$/.exec(authorization);
  if (!m) return false;
  try {
    const [, header, claims, signature, k] = m;
    const point = fromB64url(k);
    if (toB64url(await sha256(point)) !== keyHash) return false;
    const key = await crypto.subtle.importKey('raw', point, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
    if (!(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, fromB64url(signature), text.encode(`${header}.${claims}`)))) return false;
    const { aud, exp } = JSON.parse(new TextDecoder().decode(fromB64url(claims)));
    const now = Date.now() / 1000;
    // (A computer's clock may be some minutes off.)
    return aud === origin && exp > now - 600 && exp < now + 86_400 + 600;
  } catch {
    return false;
  }
}

// ---- Apple ----

let made;

/**
 * The site's word to Apple that it's Glass. Apple refuses new ones made too often, so each is
 * used for half an hour, and says it's from the start of that half hour wherever it was made.
 */
async function appleToken(env, fresh) {
  const now = Math.floor(Date.now() / 1000);
  const at = fresh ? now : now - (now % TOKEN_S);
  if (made && !fresh && made.keyId === env.APNS_KEY_ID && made.at >= at) return made.token;
  const der = Uint8Array.from(atob(env.APNS_KEY.replace(/-----[^-]+-----|\\n|\s/g, '')), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const part = (v) => toB64url(text.encode(JSON.stringify(v)));
  const unsigned = `${part({ alg: 'ES256', kid: env.APNS_KEY_ID })}.${part({ iss: env.APNS_TEAM || TEAM, iat: at })}`;
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, text.encode(unsigned));
  made = { keyId: env.APNS_KEY_ID, at, token: `${unsigned}.${toB64url(new Uint8Array(signature))}` };
  return made.token;
}
