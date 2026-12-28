// Introduces a browser to a Glass host for remote access over WebRTC. One Durable Object
// per host. The host holds a WebSocket here (proving it owns the key its id derives from);
// browsers send an offer, the host answers. Nothing else passes through: the media and
// input then flow directly between the two, end-to-end encrypted. The host signs its
// answers, so even this service can't impersonate it.
//
// Going offline. A computer that's gone can't say so, so one whose owner asked for it leaves a
// notification here beforehand, sealed for their phone like any other (src/push.js). It goes
// out once, when the computer hasn't been heard for a few minutes, and is kept nowhere else.

import { DurableObject } from 'cloudflare:workers';
import { MAX_MESSAGE, send } from './push.js';

const MAX_CLIENTS = 32;
const MAX_OFFERS_PER_SOCKET = 5;
// A browser's offer lists its ICE candidates on every m-line (data + 4 video), and Cloudflare
// TURN alone gives a dozen each: 20 KB was outgrown. A Durable Object message can be 1 MiB.
const MAX_SDP = 128 * 1024;
// How long a command waits for its computer (a script may take a minute).
const RELAY_WAIT_MS = 70_000;
const RELAY_IN_FLIGHT = 4;
// Host connections that haven't signed in yet: a real one does at once, so the oldest go first.
const MAX_UNSIGNED_HOSTS = 4;
// How long without a word from a computer means it's offline: longer than an update, a restart
// of Glass or a change of network takes. (It says something every 20 seconds.)
const OFFLINE_AFTER_MS = 4 * 60_000;
const MAX_NOTES = 16;
const NOTE_TRIES = 3;

export class Introducer extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    // The host's heartbeat, answered without waking this object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('ping', 'pong'));
    // Commands waiting for the host's answer (id → the socket it went to, and how to answer it);
    // lives only while a request is open.
    this.pending = new Map();
  }

  async fetch(request) {
    const url = new URL(request.url);
    // For glassdesk.dev/computers. Not secret: a browser that connects is told the same.
    if (url.searchParams.get('role') === 'status') return Response.json({ online: Boolean(this.host()) });
    if (url.searchParams.get('role') === 'relay' && request.method === 'POST') return this.relay(request);
    if (request.headers.get('Upgrade') !== 'websocket') return new Response('Expected a WebSocket', { status: 426 });
    const role = url.searchParams.get('role');
    const hostId = url.searchParams.get('id');
    const { 0: client, 1: server } = new WebSocketPair();
    if (role === 'host') {
      const nonce = randomId(24);
      const unsigned = this.ctx.getWebSockets('host').map((ws) => ({ ws, meta: ws.deserializeAttachment() })).filter(({ meta }) => !meta?.authed);
      unsigned.sort((a, b) => (a.meta?.at ?? 0) - (b.meta?.at ?? 0));
      for (const { ws } of unsigned.slice(0, Math.max(0, unsigned.length + 1 - MAX_UNSIGNED_HOSTS))) ws.close(4008, 'never signed in');
      this.ctx.acceptWebSocket(server, ['host']);
      server.serializeAttachment({ role: 'host', hostId, nonce, site: url.searchParams.get('site'), authed: false, at: Date.now() });
      server.send(JSON.stringify({ t: 'challenge', nonce }));
    } else {
      if (this.ctx.getWebSockets('client').length >= MAX_CLIENTS) return new Response('Busy', { status: 503 });
      const session = randomId(12);
      const iceServers = await turnServers(this.env).catch(() => []);
      this.ctx.acceptWebSocket(server, ['client', `session:${session}`]);
      server.serializeAttachment({ role: 'client', session, ip: request.headers.get('X-Client-IP'), iceServers, offers: 0 });
      server.send(JSON.stringify({ t: 'hello', online: Boolean(this.host()), iceServers }));
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  /**
   * Hands a signed command or an enrollment (from /api/account) to the host and returns its
   * answer. This object only carries them: the host checks the passkey's signature itself.
   */
  async relay(request) {
    const host = this.host();
    if (!host) return Response.json({ ok: false, message: 'This computer is offline, or remote access is turned off on it.' }, { status: 409 });
    let body;
    try {
      body = await request.json();
    } catch {
      return Response.json({ ok: false, message: 'bad request' }, { status: 400 });
    }
    const { kind, ...payload } = body ?? {};
    if (kind !== 'command' && kind !== 'enroll') return Response.json({ ok: false, message: 'bad request' }, { status: 400 });
    // A few at a time: a flood of commands never reaches the computer.
    if (this.pending.size >= RELAY_IN_FLIGHT) return Response.json({ ok: false, message: 'This computer is busy with other actions. Try again in a moment.' }, { status: 429 });
    const id = randomId(12);
    const socket = host.deserializeAttachment()?.nonce;
    const answer = new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        resolve({ ok: false, message: "The computer didn't answer in time." });
      }, RELAY_WAIT_MS);
      this.pending.set(id, {
        socket,
        done: (r) => {
          clearTimeout(timer);
          this.pending.delete(id);
          resolve(r);
        },
      });
    });
    try {
      host.send(JSON.stringify({ t: kind, id, ...payload }));
    } catch {
      this.hostGone(socket);
    }
    return Response.json(await answer);
  }

  /** A host's connection ended: nothing sent over it will be answered, so don't wait for it. */
  hostGone(socket) {
    for (const { socket: to, done } of [...this.pending.values()]) {
      if (to === socket) done({ ok: false, message: 'The computer went away before answering. It may have done it anyway: check before trying again.' });
    }
  }

  /**
   * The host's newest signed-in connection. A host that reconnected can leave an older
   * socket behind that looks open but goes nowhere; offers must never be sent to it.
   */
  host() {
    let best;
    for (const ws of this.ctx.getWebSockets('host')) {
      const meta = ws.deserializeAttachment();
      if (meta?.authed && (!best || (meta.authedAt ?? 0) >= (best.meta.authedAt ?? 0))) best = { ws, meta };
    }
    return best?.ws;
  }

  async webSocketMessage(ws, raw) {
    let msg;
    try {
      msg = JSON.parse(typeof raw === 'string' ? raw : new TextDecoder().decode(raw));
    } catch {
      return;
    }
    const meta = ws.deserializeAttachment() ?? {};
    if (meta.role === 'host') return this.fromHost(ws, meta, msg);
    if (meta.role === 'client') return this.fromClient(ws, meta, msg);
  }

  async fromHost(ws, meta, msg) {
    if (!meta.authed) {
      if (msg.t !== 'auth' || !(await verifyHost(meta.hostId, meta.nonce, msg.key, msg.sig))) {
        ws.close(4001, 'unauthorized');
        return;
      }
      // One live host per id: a newer connection replaces an older one.
      for (const other of this.ctx.getWebSockets('host')) {
        if (other === ws) continue;
        this.hostGone(other.deserializeAttachment()?.nonce);
        other.close(4000, 'replaced');
      }
      ws.serializeAttachment({ ...meta, authed: true, authedAt: Date.now() });
      ws.send(JSON.stringify({ t: 'ready' }));
      return;
    }
    if (msg.t === 'whenOffline') return this.keepNotes(msg.notes, meta.site);
    if (msg.t === 'result' && typeof msg.id === 'string') {
      this.pending.get(msg.id)?.done({ ok: msg.ok === true, message: String(msg.message ?? '').slice(0, 2500) });
      return;
    }
    if ((msg.t === 'answer' || msg.t === 'error') && typeof msg.session === 'string') {
      const [client] = this.ctx.getWebSockets(`session:${msg.session}`);
      if (!client) return;
      const { t, sdp, sig, msg: text } = msg;
      client.send(JSON.stringify(t === 'answer' ? { t, sdp, sig } : { t, msg: text }));
    }
  }

  async fromClient(ws, meta, msg) {
    if (msg.t !== 'offer' || typeof msg.sdp !== 'string') return;
    if (msg.sdp.length > MAX_SDP) {
      ws.send(JSON.stringify({ t: 'error', msg: 'This browser offered a connection too large to pass on.' }));
      return;
    }
    if (meta.offers >= MAX_OFFERS_PER_SOCKET) {
      ws.close(4029, 'too many offers');
      return;
    }
    ws.serializeAttachment({ ...meta, offers: meta.offers + 1 });
    const host = this.host();
    if (!host) {
      ws.send(JSON.stringify({ t: 'error', msg: "This computer is offline, or remote access is turned off on it." }));
      return;
    }
    host.send(JSON.stringify({ t: 'offer', session: meta.session, sdp: msg.sdp, ip: meta.ip, iceServers: meta.iceServers }));
  }

  async webSocketClose(ws, code) {
    await this.ended(ws);
    try { ws.close(code, 'closing'); } catch {}
  }

  async webSocketError(ws) {
    await this.ended(ws);
  }

  async ended(ws) {
    const meta = ws.deserializeAttachment();
    if (meta?.role !== 'host') return;
    this.hostGone(meta.nonce);
    // From here on it isn't heard, unless it's here on a newer connection.
    const other = this.ctx.getWebSockets('host').some((w) => w !== ws && w.deserializeAttachment()?.authed);
    if (meta.authed && !other && (await this.ctx.storage.get('notes'))) await this.ctx.storage.put('gone', Date.now());
  }

  // ---- When it goes offline ----

  /** The notes to send when this computer is gone, in place of those it left before. None: it takes them back. */
  async keepNotes(notes, site) {
    const fits = (v, max) => typeof v === 'string' && v.length <= max;
    const kept = (Array.isArray(notes) ? notes : [])
      .filter((n) => fits(n?.to, 256) && fits(n.auth, 1024) && fits(n.body, Math.ceil((MAX_MESSAGE * 4) / 3)))
      .slice(0, MAX_NOTES)
      .map(({ to, auth, body }) => ({ to, auth, body }));
    if (!kept.length && !(await this.ctx.storage.get('notes'))) return;
    await this.ctx.storage.deleteAll();
    if (!kept.length) return this.ctx.storage.deleteAlarm();
    await this.ctx.storage.put('notes', { site, kept, tries: 0 });
    await this.ctx.storage.setAlarm(Date.now() + this.patience());
  }

  /** Looks whether the computer is still there, for as long as it has notes here. */
  async alarm() {
    const left = await this.ctx.storage.get('notes');
    if (!left) return;
    const host = this.host();
    // Its connection can look open long after the power went: what counts is when it last spoke.
    const spoke = host && Math.max(host.deserializeAttachment().authedAt, this.ctx.getWebSocketAutoResponseTimestamp(host)?.getTime() ?? 0);
    // No connection, and nothing says since when: from now. (This site restarting ends them all.)
    const since = spoke ?? (await this.ctx.storage.get('gone')) ?? Date.now();
    if (host) await this.ctx.storage.delete('gone');
    else await this.ctx.storage.put('gone', since);
    const due = since + this.patience();
    if (Date.now() < due) return this.ctx.storage.setAlarm(due);

    const again = [];
    for (const note of left.kept) {
      const url = new URL('/api/push', left.site);
      url.searchParams.set('to', note.to);
      const headers = { authorization: note.auth, 'content-encoding': 'aes128gcm', ttl: '43200', urgency: 'high' };
      const status = await send(new Request(url, { method: 'POST', headers, body: fromB64url(note.body) }), this.env, url).then((r) => r.status, () => 502);
      if (status === 429 || status >= 500) again.push(note);
    }
    // Once each. When it's back, it leaves new ones.
    if (!again.length || left.tries + 1 >= NOTE_TRIES) return this.ctx.storage.deleteAll();
    await this.ctx.storage.put('notes', { ...left, kept: again, tries: left.tries + 1 });
    await this.ctx.storage.setAlarm(Date.now() + Math.min(60_000, this.patience()));
  }

  /** (Tests can't wait as long.) */
  patience() {
    return Number(this.env.OFFLINE_AFTER_MS) || OFFLINE_AFTER_MS;
  }
}

/** The host proves it holds the key whose fingerprint is its id. */
async function verifyHost(hostId, nonce, keyB64, sigB64) {
  return (await verifySigned(keyB64, `glass-signal-v1\n${nonce}`, sigB64)) === hostId;
}

/**
 * The id of the host whose key (`keyB64`, a raw P-256 point) signed `message`, or null.
 * The id is the key's fingerprint, so only the key's holder speaks for it.
 */
export async function verifySigned(keyB64, message, sigB64) {
  try {
    const keyBytes = fromB64url(keyB64);
    const key = await crypto.subtle.importKey('raw', keyBytes, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
    const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, fromB64url(sigB64), new TextEncoder().encode(message));
    return ok ? await hostIdFor(keyBytes) : null;
  } catch {
    return null;
  }
}

/** The introducer's id for a host: the first 16 bytes of its key's SHA-256. */
export async function hostIdFor(keyBytes) {
  return toB64url(new Uint8Array(await crypto.subtle.digest('SHA-256', keyBytes)).slice(0, 16));
}

/** Which of these hosts are connected here now: { id: true | false }. */
export async function hostsOnline(env, ids) {
  const entries = await Promise.all(
    ids.map((id) =>
      env.INTRODUCER.get(env.INTRODUCER.idFromName(id))
        .fetch(`https://introducer/?role=status&id=${id}`)
        .then((r) => r.json())
        .then((r) => [id, Boolean(r.online)], () => [id, false]),
    ),
  );
  return Object.fromEntries(entries);
}

/** Short-lived TURN credentials: your own coturn (self-hosting), or Cloudflare Realtime. */
async function turnServers(env) {
  if (env.TURN_URLS && env.TURN_SECRET) return [await coturnCredentials(env.TURN_URLS, env.TURN_SECRET)];
  if (!env.TURN_KEY_ID || !env.TURN_KEY_API_TOKEN) return [];
  const res = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`, {
    method: 'POST',
    headers: { authorization: `Bearer ${env.TURN_KEY_API_TOKEN}`, 'content-type': 'application/json' },
    body: JSON.stringify({ ttl: 86400 }),
  });
  if (!res.ok) return [];
  const { iceServers } = await res.json();
  // Only TURN entries: everyone already uses Cloudflare's public STUN.
  return (Array.isArray(iceServers) ? iceServers : [iceServers])
    .map((s) => ({ ...s, urls: [].concat(s.urls).filter((u) => u.startsWith('turn')) }))
    .filter((s) => s.urls.length);
}

/**
 * coturn's `use-auth-secret` scheme (TURN REST API): the username is an expiry time, the
 * password its HMAC-SHA1 under the shared secret. `urls`: comma-separated turn: URLs.
 */
export async function coturnCredentials(urls, secret, now = Date.now()) {
  const username = `${Math.floor(now / 1000) + 86400}:glass`;
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-1' }, false, ['sign']);
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(username)));
  return {
    urls: urls.split(',').map((u) => u.trim()).filter((u) => u.startsWith('turn')),
    username,
    credential: btoa(String.fromCharCode(...mac)),
  };
}

function randomId(bytes) {
  return toB64url(crypto.getRandomValues(new Uint8Array(bytes)));
}

export function toB64url(bytes) {
  let s = '';
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function fromB64url(text) {
  const s = atob(text.replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(s, (c) => c.charCodeAt(0));
}
