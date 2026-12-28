// A WebTransport-shaped connection over a WebSocket (web/ws-transport.js), against a fake
// socket: what goes on the wire, what comes off it, and how it ends.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Frame, HOST_STREAMS, WsTransport } from '../../web/ws-transport.js';

class FakeSocket {
  constructor(url) {
    this.url = url;
    this.sent = [];
    this.bufferedAmount = 0;
    this.isClosed = false;
    FakeSocket.last = this;
  }
  send(bytes) { this.sent.push(new Uint8Array(bytes)); }
  close() { this.isClosed = true; }
  open() { this.onopen(); }
  drop() { this.onclose({ code: 1006, reason: '' }); }
  /** A message from the host. */
  say(kind, id, bytes = []) {
    const frame = new Uint8Array(5 + bytes.length);
    frame[0] = kind;
    new DataView(frame.buffer).setUint32(1, id, true);
    frame.set(bytes, 5);
    this.onmessage({ data: frame.buffer });
  }
  datagram(bytes) { this.onmessage({ data: new Uint8Array([Frame.DATAGRAM, ...bytes]).buffer }); }
}
globalThis.WebSocket = FakeSocket;

const pause = (ms = 1) => new Promise((r) => setTimeout(r, ms));
/** [kind, stream id, ...payload] of what was sent on a stream. */
const read = (frame) => [frame[0], new DataView(frame.buffer).getUint32(1, true), ...frame.subarray(5)];

async function connected() {
  const t = new WsTransport('wss://mac/ws');
  const socket = FakeSocket.last;
  socket.open();
  await t.ready;
  return { t, socket };
}

test('it is ready once the socket is open', async () => {
  const t = new WsTransport('wss://mac/ws');
  let ready = false;
  t.ready.then(() => { ready = true; });
  await pause();
  assert.equal(ready, false);
  assert.equal(FakeSocket.last.url, 'wss://mac/ws');
  assert.equal(FakeSocket.last.binaryType, 'arraybuffer');
  FakeSocket.last.open();
  await t.ready;
});

test('a socket that never opens is a connection that never came up', async () => {
  const t = new WsTransport('wss://mac/ws');
  FakeSocket.last.drop();
  await assert.rejects(t.ready);
  await t.closed;
});

test('datagrams go both ways, whole', async () => {
  const { t, socket } = await connected();
  await t.datagrams.createWritable().getWriter().write(new Uint8Array([7, 8, 9]));
  assert.deepEqual([...socket.sent[0]], [Frame.DATAGRAM, 7, 8, 9]);
  socket.datagram([1, 2]);
  const { value } = await t.datagrams.readable.getReader().read();
  assert.deepEqual([...value], [1, 2]);
});

test('a reader that is behind loses datagrams instead of queueing them without end', async () => {
  const { t, socket } = await connected();
  for (let i = 0; i < 5000; i++) socket.datagram([i & 255]);
  const reader = t.datagrams.readable.getReader();
  t.close();
  let got = 0;
  while (!(await reader.read()).done) got++;
  assert.ok(got > 0 && got < 1000, `${got} kept`);
});

test('a two-way stream carries bytes both ways and says when it ends', async () => {
  const { t, socket } = await connected();
  const { readable, writable } = await t.createBidirectionalStream();
  const writer = writable.getWriter();
  await writer.write(new Uint8Array([1, 2]));
  await writer.close();
  const [open, data, end] = socket.sent.map(read);
  const id = open[1];
  assert.deepEqual([open, data, end], [[Frame.OPEN_BI, id], [Frame.DATA, id, 1, 2], [Frame.END, id]]);
  const reader = readable.getReader();
  socket.say(Frame.DATA, id, [3, 4]);
  assert.deepEqual([...(await reader.read()).value], [3, 4]);
  socket.say(Frame.END, id);
  assert.equal((await reader.read()).done, true);
});

test('streams have ids of their own', async () => {
  const { t, socket } = await connected();
  await t.createUnidirectionalStream();
  await t.createUnidirectionalStream();
  const [a, b] = socket.sent.map(read);
  assert.equal(a[0], Frame.OPEN_UNI);
  assert.notEqual(a[1], b[1]);
  assert.ok(a[1] < HOST_STREAMS && b[1] < HOST_STREAMS);
});

test('an aborted stream is cut off, not ended: the host must not take half a file for a whole one', async () => {
  const { t, socket } = await connected();
  const writer = (await t.createUnidirectionalStream()).getWriter();
  await writer.write(new Uint8Array([1]));
  await writer.abort();
  assert.deepEqual(socket.sent.map((f) => f[0]), [Frame.OPEN_UNI, Frame.DATA, Frame.RESET]);
});

test('streams the host opens arrive with their bytes', async () => {
  const { t, socket } = await connected();
  const incoming = t.incomingUnidirectionalStreams.getReader();
  socket.say(Frame.OPEN_UNI, HOST_STREAMS + 1);
  socket.say(Frame.DATA, HOST_STREAMS + 1, [5]);
  socket.say(Frame.END, HOST_STREAMS + 1);
  const reader = (await incoming.read()).value.getReader();
  assert.deepEqual([...(await reader.read()).value], [5]);
  assert.equal((await reader.read()).done, true);
});

test('a stream the host cuts off fails for whoever reads it', async () => {
  const { t, socket } = await connected();
  const incoming = t.incomingUnidirectionalStreams.getReader();
  socket.say(Frame.OPEN_UNI, HOST_STREAMS + 1);
  const reader = (await incoming.read()).value.getReader();
  socket.say(Frame.RESET, HOST_STREAMS + 1);
  await assert.rejects(reader.read());
});

test('a big write goes in pieces, in order, so input can go between them', async () => {
  const { t, socket } = await connected();
  const writer = (await t.createUnidirectionalStream()).getWriter();
  const big = new Uint8Array(200_000).map((_, i) => i % 251);
  await writer.write(big);
  const pieces = socket.sent.slice(1).map((f) => f.subarray(5));
  assert.ok(pieces.every((p) => p.length <= 64 * 1024));
  assert.deepEqual(Buffer.concat(pieces), Buffer.from(big));
});

test('a stream waits while the socket is backed up', async () => {
  const { t, socket } = await connected();
  const writer = (await t.createUnidirectionalStream()).getWriter();
  socket.bufferedAmount = 10_000_000;
  let written = false;
  const write = writer.write(new Uint8Array([1])).then(() => { written = true; });
  await pause(40);
  assert.equal(written, false);
  socket.bufferedAmount = 0;
  await write;
});

test('closing ends everything', async () => {
  const { t, socket } = await connected();
  const { readable } = await t.createBidirectionalStream();
  const reader = readable.getReader();
  const datagrams = t.datagrams.readable.getReader();
  t.close();
  assert.equal(socket.isClosed, true);
  await t.closed;
  await assert.rejects(reader.read());
  assert.equal((await datagrams.read()).done, true);
  await assert.rejects(t.createUnidirectionalStream());
});

test('a lost socket ends it too, also for a write that was waiting', async () => {
  const { t, socket } = await connected();
  const writer = (await t.createUnidirectionalStream()).getWriter();
  socket.bufferedAmount = 10_000_000;
  const write = writer.write(new Uint8Array([1]));
  socket.drop();
  await assert.rejects(write);
  await t.closed;
});
