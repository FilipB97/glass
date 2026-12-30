// A WebTransport-shaped connection over a WebSocket to the page's own host, for when
// WebTransport doesn't open: Safari on an iPhone opens the first one, and then every
// later one fails or hangs for as long as it's in front, while its other connections work.
// It offers what worker.js uses: datagrams, streams opened here, and one-way streams
// opened by the host. crates/glass-host/src/ws_bridge.rs is the other end.
//
// Each message is a kind (Frame), then for a stream its id (u32, little endian), then bytes.

export const Frame = { DATAGRAM: 0, OPEN_BI: 1, OPEN_UNI: 2, DATA: 3, END: 4, RESET: 5 };
/** Stream ids from here up are the host's; ours are below. */
export const HOST_STREAMS = 0x80000000;

const HEADER = 5;
// A big write goes in pieces this size, so input gets its turn between them.
const CHUNK = 64 * 1024;
const BUFFER_HIGH = 256 * 1024;
const BUFFER_POLL_MS = 10;
const DATAGRAMS_KEPT = 256;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export class WsTransport {
  constructor(url) {
    this.ended = false;
    this.nextId = 1;
    this.readers = new Map(); // stream id -> controller of its readable side
    this.ready = new Promise((resolve, reject) => { this.resolveReady = resolve; this.rejectReady = reject; });
    this.ready.catch(() => {});
    this.closed = new Promise((resolve) => { this.resolveClosed = resolve; });

    this.incomingUnidirectionalStreams = new ReadableStream({ start: (c) => { this.incoming = c; } });
    this.datagrams = {
      readable: new ReadableStream({ start: (c) => { this.datagramsIn = c; } }, { highWaterMark: DATAGRAMS_KEPT }),
      createWritable: () => new WritableStream({ write: (bytes) => this.sendDatagram(bytes) }),
      maxDatagramSize: 1200,
    };

    this.socket = new WebSocket(url);
    this.socket.binaryType = 'arraybuffer';
    this.socket.onopen = () => this.resolveReady();
    this.socket.onclose = () => this.end('connection lost');
    this.socket.onmessage = ({ data }) => this.onMessage(new Uint8Array(data));
  }

  onMessage(frame) {
    const kind = frame[0];
    if (kind === Frame.DATAGRAM) {
      // A full queue means the reader is behind: drop, as the network would.
      if (this.datagramsIn.desiredSize > 0) this.datagramsIn.enqueue(frame.subarray(1));
      return;
    }
    const id = new DataView(frame.buffer).getUint32(1, true);
    if (kind === Frame.OPEN_UNI) {
      this.incoming.enqueue(this.readable(id));
      return;
    }
    const reader = this.readers.get(id);
    if (kind === Frame.DATA) {
      reader?.enqueue(frame.subarray(HEADER));
      return;
    }
    this.readers.delete(id);
    if (kind === Frame.END) reader?.close();
    else reader?.error(new Error('stream reset'));
  }

  readable(id) {
    return new ReadableStream({
      start: (c) => { this.readers.set(id, c); },
      cancel: () => { this.readers.delete(id); },
    });
  }

  writable(id) {
    return new WritableStream({
      write: async (bytes) => {
        for (let at = 0; at < bytes.byteLength; at += CHUNK) {
          await this.drained();
          this.send(Frame.DATA, id, bytes.subarray(at, at + CHUNK));
        }
      },
      close: () => this.send(Frame.END, id),
      abort: () => this.send(Frame.RESET, id),
    });
  }

  /** Waits until the socket has room, and throws if it has gone. */
  async drained() {
    while (!this.ended && this.socket.bufferedAmount > BUFFER_HIGH) await sleep(BUFFER_POLL_MS);
    if (this.ended) throw new Error('connection closed');
  }

  send(kind, id, bytes = new Uint8Array()) {
    if (this.ended) return;
    const frame = new Uint8Array(HEADER + bytes.byteLength);
    frame[0] = kind;
    new DataView(frame.buffer).setUint32(1, id, true);
    frame.set(bytes, HEADER);
    this.socket.send(frame);
  }

  sendDatagram(bytes) {
    if (this.ended) return;
    const frame = new Uint8Array(1 + bytes.byteLength);
    frame[0] = Frame.DATAGRAM;
    frame.set(bytes, 1);
    this.socket.send(frame);
  }

  async createBidirectionalStream() {
    const id = this.open(Frame.OPEN_BI);
    return { readable: this.readable(id), writable: this.writable(id) };
  }

  async createUnidirectionalStream() {
    return this.writable(this.open(Frame.OPEN_UNI));
  }

  open(kind) {
    if (this.ended) throw new Error('connection closed');
    const id = this.nextId++;
    this.send(kind, id);
    return id;
  }

  close() {
    this.socket.close();
    this.end('closed');
  }

  end(reason) {
    if (this.ended) return;
    this.ended = true;
    this.rejectReady(new Error(reason)); // closed before it was up, it never comes up
    for (const reader of this.readers.values()) reader.error(new Error(reason));
    this.readers.clear();
    this.datagramsIn.close();
    this.incoming.close();
    this.resolveClosed({ reason });
  }
}
