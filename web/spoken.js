// Dictation's rules, apart from any page: what each press means, and how what was heard is
// written. The same as the iPhone app's (ios/Glass/Tools/Dictation/Hold.swift, Spoken.swift).

/** Shorter than this (ms) wasn't meant to say anything. */
const LEAST_MS = 300;
/** How soon (ms) the second tap comes. */
export const AGAIN_MS = 350;
/** How far (px) away is away. */
const FAR_PX = 70;

/**
 * Holding to talk. Hold and let go: it's typed. Tap twice: it stays on until the next tap.
 * Slide away and let go: it never was. Each press answers with what to do: 'start', 'finish',
 * 'discard', 'hint' or undefined.
 */
export class Hold {
  state = 'idle'; // 'held', 'tapped' (a second tap may follow), 'locked'
  since = 0;
  away = false;

  get locked() { return this.state === 'locked'; }
  get tapped() { return this.state === 'tapped'; }

  down(now) {
    this.away = false;
    if (this.state === 'held') return undefined;
    // The tap that ends it. Letting go of it is nothing.
    if (this.locked) { this.state = 'idle'; return 'finish'; }
    this.state = this.tapped && now - this.since <= AGAIN_MS ? 'locked' : 'held';
    this.since = now;
    return 'start';
  }
  moved(dx, dy) {
    if (this.state === 'held') this.away = Math.hypot(dx, dy) > FAR_PX;
  }
  up(now) {
    if (this.state !== 'held') return undefined;
    const { away } = this;
    this.away = false;
    if (!away && now - this.since < LEAST_MS) {
      this.state = 'tapped';
      this.since = now;
      return 'discard';
    }
    this.state = 'idle';
    return away ? 'discard' : 'finish';
  }
  /** A mouse clicks rather than taps twice: let go at once, it stays on. True if it does. */
  keep(now) {
    if (this.state !== 'held' || now - this.since >= LEAST_MS) return false;
    this.state = 'locked';
    this.away = false;
    return true;
  }
  /** A whole short press at once (a key that turned out not to be held). */
  tap(now) {
    if (this.tapped && now - this.since <= AGAIN_MS) { this.state = 'locked'; return 'start'; }
    if (this.locked) { this.state = 'idle'; return 'finish'; }
    if (this.state !== 'held') { this.state = 'tapped'; this.since = now; }
    return undefined;
  }
  /** No second tap came. */
  waited() {
    if (!this.tapped) return undefined;
    this.state = 'idle';
    return 'hint';
  }
  /** Once to start and once to stop: a mouse click, or a keyboard's press of the button. */
  toggle() {
    const start = this.state === 'idle' || this.tapped;
    this.state = start ? 'locked' : 'idle';
    this.away = false;
    return start ? 'start' : 'finish';
  }
  cancel() {
    const on = this.state === 'held' || this.locked;
    this.state = 'idle';
    this.away = false;
    return on ? 'discard' : undefined;
  }
}

// What people say while they think, by language: "um" is a word in German and Portuguese,
// "er" in German, "eh" in Spanish. Other languages are left as they are.
const FILLERS = {
  en: '[Uu]+m+|[Uu]+h+m*|[Ee]+rm+',
  de: '[Ää]+h+m*|[Öö]+h+m*|[Ee]+hm+',
  fr: '[Ee]uh+|[Hh]eu+',
  nl: '[Uu]+h+m*|[Ee]+hm+',
  it: '[Ee]+hm+',
  es: '[Ee]+hm+',
};

/** `text` without its ums and uhs. */
export function withoutFillers(text, language) {
  const one = FILLERS[language.split(/[-_]/)[0].toLowerCase()];
  if (!one) return text;
  // On its own: not in "umbrella", "uh-huh", "um.edu" or "~/um".
  const alone = String.raw`(?<![\p{L}\p{N}'’\-_./@#~])(?:${one})(?![\p{L}\p{N}'’\-_/@]|\.[\p{L}\p{N}])`;
  let find;
  // Older Safaris can't look behind: the ums stay.
  try { find = new RegExp(String.raw`${alone}(?:(?:\.{3}|[,…])?\s+${alone})*(\.{3}|[,…])?`, 'gu'); } catch { return text; }
  let out = '';
  let from = 0;
  for (const m of text.matchAll(find)) {
    if (m.index < from) continue;
    out += text.slice(from, m.index);
    from = m.index + m[0].length;
    let rest = text.slice(from);
    const before = out.trimEnd().at(-1);
    if (before === undefined || '.?!…'.includes(before) || /\n$/.test(out)) {
      // It opened the sentence: whatever follows does now.
      rest = rest.trimStart();
      if (/^[.?!]/.test(rest)) rest = rest.replace(/^[.?!\s]+/, '');
      from = text.length - rest.length;
      const c = [...rest][0];
      if (/^\p{Lu}/u.test(m[0]) && c && c !== c.toUpperCase()) {
        out += c.toUpperCase();
        from += c.length;
      }
    } else {
      out = out.trimEnd();
      // The commas were around it, not around what's left.
      const next = rest.trimStart()[0];
      if (out.endsWith(',') && (m[1] || !next || '.?!'.includes(next))) out = out.slice(0, -1);
    }
  }
  return (out + text.slice(from)).trim();
}

/** The letters and digits of it, however it's spaced and written. */
const bare = (s) => s.normalize('NFKD').replace(/[^\p{L}\p{N}]/gu, '').toLowerCase();

/** Their own words, spelled as they spell them: "glass desk" is GlassDesk. */
export function ownWords(text, words) {
  const known = new Map();
  for (const w of words) {
    const key = bare(w);
    if (key.length >= 2 && !known.has(key)) known.set(key, w);
  }
  if (!known.size) return text;
  const parts = [...text.matchAll(/[\p{L}\p{N}\p{M}]+/gu)].map((m) => ({ at: m.index, end: m.index + m[0].length, key: bare(m[0]) }));
  let out = '';
  let from = 0;
  for (let i = 0; i < parts.length; ) {
    let took = 1;
    for (let n = Math.min(4, parts.length - i); n >= 1; n--) {
      const some = parts.slice(i, i + n);
      if (!some.every((p, j) => !j || /^[ \-._]?$/.test(text.slice(some[j - 1].end, p.at)))) continue;
      const key = some.map((p) => p.key).join('');
      // Short ones only in one piece: "to do" isn't always a name.
      if ((n > 1 && key.length < 4) || !known.has(key)) continue;
      out += text.slice(from, some[0].at) + known.get(key);
      from = some[n - 1].end;
      took = n;
      break;
    }
    i += took;
  }
  return out + text.slice(from);
}

/** From what was heard to what's written. */
export function written(heard, { language, fillers = true, words = [] }) {
  const text = heard.trim();
  return ownWords(fillers ? withoutFillers(text, language) : text, words);
}

/** Chinese, Japanese and Thai are written without spaces. */
const UNSPACED = /[\u0e00-\u0e7f\u3000-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef\u{20000}-\u{3ffff}]/u;

/** `text` as it goes after `before` (the last character there, if known): with a space if it needs one. */
export function after(before, text) {
  const next = [...text][0];
  if (!before || !next || /\s/.test(before) || /\s/.test(next)) return text;
  if ('([{<“‘«¿¡"\'`/\\@#$~_-'.includes(before) || ',.;:!?)]}>”’»…%"\''.includes(next)) return text;
  return UNSPACED.test(before) || UNSPACED.test(next) ? text : ` ${text}`;
}
