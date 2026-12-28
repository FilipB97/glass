// Dictation: hold the button, speak, let go, and it's typed where the computer's text cursor
// is (or in the chat box here). The browser turns speech into text on this device where it can.
// Else the owner's computer does, if it's able to (the host's speech.rs), else the browser's
// maker does, online, which is asked about once.
// The rules are the iPhone app's (spoken.js).

import './vendor/ui-sdk/web/dialog.js';
import './vendor/ui-sdk/web/button.js';
import { confirm } from './vendor/ui-sdk/web/alert-dialog.js';
import { onPress, setPressed } from './ui.js';
import { AGAIN_MS, Hold, after, written } from './spoken.js';

const SETTINGS_KEY = 'glass.dictation';
const HISTORY_KEY = 'glass.dictationHistory';
const MOST_KEPT = 50;
const MOST_WORDS = 100;
/** The last words have this long to settle after letting go. */
const PATIENCE_MS = 2000;
const PATIENCE_THERE_MS = 8000; // the sound may still be on its way
const SEND_SAMPLES = 1600; // a tenth of a second at a time
const UNDO_MS = 6000;
const WATCH_MS = 10_000; // after the last of it
/** Getting a language onto this device: some browsers say they will and never do. */
const INSTALL_MS = 120_000;
/** Long enough to see whether another key follows, and shorter than taking a breath. */
const KEY_DELAY_MS = 150;

const Recognition = window.SpeechRecognition ?? window.webkitSpeechRecognition;
// Whether the computer could do the listening: it's sent the sound.
const canSend = Boolean(navigator.mediaDevices?.getUserMedia && window.AudioWorkletNode);
const supported = Boolean(window.isSecureContext && (Recognition || canSend));
const android = /Android/.test(navigator.userAgent);
const mac = /Macintosh|Mac OS X/.test(navigator.userAgent) && navigator.maxTouchPoints < 2;
const maker = /Edg\//.test(navigator.userAgent) ? 'Microsoft' : /Chrome\/|CriOS\//.test(navigator.userAgent) ? 'Google' : /Safari\//.test(navigator.userAgent) ? 'Apple' : 'its maker';

// What browsers are known to understand; there's no way to ask for a list.
const LANGUAGES = ['ar-SA', 'bg-BG', 'ca-ES', 'cs-CZ', 'da-DK', 'de-DE', 'el-GR', 'en-AU', 'en-CA', 'en-GB', 'en-IN', 'en-US', 'es-ES', 'es-MX', 'es-US', 'fi-FI', 'fr-CA', 'fr-FR', 'he-IL', 'hi-IN', 'hr-HR', 'hu-HU', 'id-ID', 'it-IT', 'ja-JP', 'ko-KR', 'ms-MY', 'nb-NO', 'nl-NL', 'pl-PL', 'pt-BR', 'pt-PT', 'ro-RO', 'ru-RU', 'sk-SK', 'sv-SE', 'th-TH', 'tr-TR', 'uk-UA', 'vi-VN', 'zh-CN', 'zh-HK', 'zh-TW'];
const names = (() => { try { return new Intl.DisplayNames(undefined, { type: 'language' }); } catch { return undefined; } })();
const nameOf = (language) => names?.of(language) ?? language;

const KEYS = [['AltRight', mac ? 'Right Option' : 'Right Alt'], ['MetaRight', mac ? 'Right Command' : 'Right Windows key'], ['ControlRight', 'Right Control'], ['ShiftRight', 'Right Shift'], ['', 'None']];

const MIC = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="6" y="3" width="6" height="11" rx="3"/><path d="M3 11a6 6 0 0 0 12 0M9 17v4M18 5h3M18 9h3M18 13h3"/></svg>';

/**
 * One go at listening. `onText(all)`: what was heard so far. `onFail(code)`: it can't go on.
 * `finish()` resolves once the last words are in, or their time is up.
 */
function listen({ language, local, phrases, onText, onFail }) {
  let before = ''; // from the times it stopped by itself
  let now = '';
  let rec;
  let stopping = false;
  let ended;
  const end = new Promise((ok) => { ended = ok; });
  let quick = 0; // times in a row it stopped at once
  const all = () => joined(before, now);

  function start() {
    const started = performance.now();
    rec = new Recognition();
    rec.lang = language;
    rec.interimResults = true;
    // Android repeats what it has settled with every new word when it goes on by itself.
    rec.continuous = !android;
    if (local) rec.processLocally = true;
    if (phrases?.length && window.SpeechRecognitionPhrase && 'phrases' in rec) {
      try { rec.phrases = phrases.map((p) => new window.SpeechRecognitionPhrase(p, 3)); } catch {}
    }
    rec.onresult = (e) => {
      now = '';
      for (const r of e.results) now = joined(now, r[0].transcript);
      onText(all());
    };
    rec.onerror = ({ error }) => {
      if (error === 'no-speech' || error === 'aborted') return;
      if (error === 'phrases-not-supported' && phrases) { phrases = undefined; return; }
      stopping = true;
      onFail(error);
    };
    rec.onend = () => {
      before = all();
      now = '';
      quick = performance.now() - started < 300 ? quick + 1 : 0;
      if (!stopping && quick >= 3) { stopping = true; onFail('aborted'); }
      if (stopping) return ended();
      // It stops after a silence, or a minute: they're still holding.
      try { start(); } catch { stopping = true; onFail('aborted'); ended(); }
    };
    rec.start();
  }
  start();
  return {
    async finish() {
      stopping = true;
      try { rec.stop(); } catch {}
      await Promise.race([end, new Promise((ok) => setTimeout(ok, PATIENCE_MS))]);
      // What it isn't sure of yet counts too.
      const text = all();
      rec.onresult = null;
      try { rec.abort(); } catch {}
      return text;
    },
    drop() {
      stopping = true;
      rec.onresult = null;
      try { rec.abort(); } catch {}
      return all();
    },
  };
}

/**
 * The same, understood by the computer: it's sent the sound (16 kHz, over the control stream, so
 * none of it is lost) and says what it heard. `control` sends to it, and what it says comes back
 * through `heard`.
 */
function createThere({ control }) {
  let ids = 0;
  const waits = new Map(); // id → what's told what the computer says
  let context;

  const open = () => navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true } });

  function send(id, samples) {
    const bytes = new Uint8Array(samples.buffer, 0, samples.length * 2);
    control({ t: 'dictate', op: 'sound', id, pcm: btoa(String.fromCharCode(...bytes)) });
  }

  return {
    heard(msg) { waits.get(msg.id)?.(msg); },

    /** Resolves once it knows `language`; rejects with why it can't. */
    prepare(language) {
      const id = ++ids;
      return new Promise((ok, no) => {
        const slow = setTimeout(() => no(new Error('It took too long')), INSTALL_MS);
        waits.set(id, (msg) => {
          if (msg.state === 'getting') return;
          clearTimeout(slow);
          waits.delete(id);
          if (msg.state === 'ready') ok(); else no(new Error(msg.msg));
        });
        control({ t: 'dictate', op: 'prepare', id, language });
      });
    },

    /** Asks for the microphone, so that nobody's asked while they speak. */
    async allow() {
      (await open()).getTracks().forEach((t) => t.stop());
    },

    listen({ language, words, onText, onFail }) {
      const id = ++ids;
      let text = '';
      let over = false; // no more sound goes out
      let graph;
      let buffer = new Int16Array(SEND_SAMPLES);
      let filled = 0;
      let ended;
      const end = new Promise((ok) => { ended = ok; });

      const hush = () => {
        over = true;
        if (!graph) return;
        graph.stream.getTracks().forEach((t) => t.stop());
        graph.node.port.onmessage = null;
        graph.node.port.postMessage('stop');
        graph.source.disconnect();
        graph = undefined;
        context.suspend().catch(() => {});
      };
      const fail = (code) => {
        const was = over;
        hush();
        waits.delete(id);
        ended();
        if (!was) onFail(code);
      };
      waits.set(id, (msg) => {
        if (msg.state === 'heard') onText(text = msg.text);
        else if (msg.state === 'done') {
          // (By itself: it has listened as long as it does.)
          hush();
          waits.delete(id);
          ended();
        } else if (msg.state === 'failed') fail('there');
      });
      // 48 kHz in fives of milliseconds, as for the microphone; three samples become one.
      const take = ({ data }) => {
        if (over) return;
        const from = new Int16Array(data);
        for (let i = 0; i + 2 < from.length; i += 3) {
          buffer[filled++] = Math.round((from[i] + from[i + 1] + from[i + 2]) / 3);
          if (filled < buffer.length) continue;
          send(id, buffer);
          filled = 0;
        }
      };
      control({ t: 'dictate', op: 'start', id, language, words });
      (async () => {
        const stream = await open();
        try {
          if (over) throw new Error('over');
          context ??= new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
          await context.resume();
          await context.audioWorklet.addModule(new URL('mic-worklet.js', import.meta.url));
          if (over) throw new Error('over');
        } catch (e) {
          stream.getTracks().forEach((t) => t.stop());
          throw e;
        }
        const node = new AudioWorkletNode(context, 'glass-mic', { numberOfOutputs: 0 });
        const source = context.createMediaStreamSource(stream);
        node.port.onmessage = take;
        graph = { stream, node, source };
        source.connect(node);
      })().catch((e) => {
        if (over) return;
        control({ t: 'dictate', op: 'cancel', id });
        fail(e.name === 'NotAllowedError' ? 'not-allowed' : 'audio-capture');
      });

      return {
        async finish() {
          if (!over) {
            if (filled) send(id, buffer.subarray(0, filled));
            hush();
            control({ t: 'dictate', op: 'finish', id });
          }
          await Promise.race([end, new Promise((ok) => setTimeout(ok, PATIENCE_THERE_MS))]);
          waits.delete(id);
          return text;
        },
        drop() {
          hush();
          waits.delete(id);
          ended();
          control({ t: 'dictate', op: 'cancel', id });
          return text;
        },
      };
    },
  };
}

function joined(a, b) {
  const [x, y] = [a.trim(), b.trim()];
  return x && y ? x + after([...x].at(-1), y) : x || y;
}

const WHY = {
  network: 'Dictation needs the internet in this browser.',
  'not-allowed': 'Allow the microphone for this site in the browser’s settings first.',
  'service-not-allowed': 'This browser can’t do dictation here.',
  'language-not-supported': 'This browser can’t do dictation in that language.',
  'audio-capture': 'No microphone found.',
  there: 'The computer couldn’t understand that. Try again.',
};

/**
 * @param control  (msg) => void, a control message to the computer
 * @param input    attachInput's: types the words, presses undo
 * @param computer () => its name, for the history
 * @param busy     () => why the microphone can't be used now, if it can't
 * @param unwatch () => void: no longer needs to know where the computer's keyboard is
 * @param onListening (on) => void: the computer's sound is quiet meanwhile, or it's heard too
 */
export function createDictation({ control, input, toast, log, storage, computer, busy = () => undefined, onListening = () => {}, unwatch = () => {} }) {
  const settings = { language: '', words: [], fillers: true, enter: false, key: mac ? 'AltRight' : '', keep: false, online: false, used: false, local: '', where: '', ...parse(SETTINGS_KEY, {}) };
  const save = () => storage((s) => s.setItem(SETTINGS_KEY, JSON.stringify(settings)));
  let history = settings.keep ? parse(HISTORY_KEY, []) : []; // while the page is open, unless it's to be kept
  const buttons = new Set(); // those that show whether it's on
  const hold = new Hold();
  let online = false; // connected, and may type there
  let theyCan = false; // the computer can do the listening
  let how; // 'local', 'online' or 'there' (the computer does it): how this language is understood here, once that's known
  let setting = false; // finding that out, or asking
  let take; // { place, session, text }: being spoken
  let ending; // let go of, and not written yet
  let last = Promise.resolve();
  let secret = false; // the computer's keyboard is in a password field
  let tail; // the end of what was dictated just before, if nothing was done there since
  let era = 0; // counts connections: words for one aren't typed into the next
  let waiting;
  let undoing;
  let watching; // timer: until nobody needs to know about password fields

  function parse(key, other) {
    try { return JSON.parse(storage((s) => s.getItem(key))) ?? other; } catch { return other; }
  }
  const language = () => settings.language || navigator.language || 'en-US';
  const say = (text, kind) => toast({ text, kind, timeout: 5000 });

  // ---- How speech is understood here ----

  const there = createThere({ control });
  const canThere = () => canSend && theyCan;
  /** Rather the computer than anything here. */
  const onlyThere = () => canThere() && (settings.where === 'computer' || !Recognition);

  /** Finds out how, asking if it's online. Must begin in a press: installing a language needs one. */
  async function setUp({ ask = true } = {}) {
    if (how || setting) return how;
    setting = true;
    const wanted = language();
    let found;
    let note;
    try {
      if (!onlyThere() && Recognition?.available && 'processLocally' in Recognition.prototype) {
        const options = { langs: [wanted], processLocally: true };
        let state = await Recognition.available(options);
        if (state !== 'available' && state !== 'unavailable' && (ask || settings.local === wanted)) {
          // (Also what it says of one that's here already, until this page has asked for it.)
          const slow = setTimeout(() => { note = toast({ text: `Getting ${nameOf(wanted)} ready…`, timeout: 0 }); }, 700);
          const got = await Promise.race([Recognition.install(options), new Promise((ok) => setTimeout(ok, INSTALL_MS))]);
          clearTimeout(slow);
          state = got === true ? 'available' : 'unavailable';
        }
        if (state === 'available') {
          found = 'local';
          settings.local = wanted;
          save();
        }
      }
    } catch (e) {
      log('info', `dictation on this device: ${e.message ?? e}`);
    }
    // The owner's own computer rather than someone's online service.
    if (!found && canThere() && settings.where !== 'device') {
      const slow = setTimeout(() => { note ??= toast({ text: `Getting ${nameOf(wanted)} ready on ${computer()}…`, timeout: 0 }); }, 700);
      try {
        await there.prepare(wanted);
        if (ask) await there.allow();
        found = 'there';
      } catch (e) {
        log('info', `dictation on the computer: ${e.message ?? e}`);
        if (ask && (onlyThere() || e.name === 'NotAllowedError')) {
          note?.dismiss();
          say(e.name === 'NotAllowedError' ? WHY['not-allowed'] : `${computer()} can’t do dictation now: ${e.message}`, 'error');
          ask = false;
        }
      }
      clearTimeout(slow);
    }
    note?.dismiss();
    if (!found && Recognition && !onlyThere() && settings.online) found = 'online';
    if (!found && Recognition && ask && await confirm({
      title: 'Use online dictation?',
      description: `This browser turns speech into text online: while you dictate, it can send your voice to ${maker}. Glass sends the computer only the words.`,
      confirmLabel: 'Use it',
      cancelLabel: 'Cancel',
    })) {
      found = 'online';
      settings.online = true;
      save();
    }
    setting = false;
    // Another language was chosen meanwhile.
    if (wanted !== language()) return undefined;
    how = found;
    if (how) log('info', `dictation: ${how}`, { language: wanted });
    return how;
  }

  // ---- Pressed, held, let go ----

  /** True if it can begin; else it's being made ready, and says so. */
  function ready() {
    if (!online) return false;
    // No question to ask: this browser can only do it one way, and may.
    if (!how && settings.online && Recognition && !Recognition.available && (!canThere() || settings.where === 'device')) how = 'online';
    return Boolean(how);
  }
  async function makeReady() {
    if (setting || !online) return;
    settings.used = true;
    save();
    if (await setUp()) say('Dictation is ready: hold the button and speak');
  }

  function act(what, place) {
    if (what === 'start') start(place);
    else if (what === 'finish') end();
    else if (what === 'discard') {
      discard();
      if (hold.tapped) wait();
    } else if (what === 'hint') say('Hold to talk, or tap twice to keep it on');
    render();
  }
  /** For the second tap. */
  function wait(hint = true) {
    clearTimeout(waiting);
    waiting = setTimeout(() => {
      const next = hold.waited();
      if (hint) act(next);
    }, AGAIN_MS + 100);
  }

  function start(place) {
    const why = busy();
    if (why) {
      hold.cancel();
      return say(why);
    }
    if (take) drop(take);
    clearUndo();
    // The cursor may have moved since the last click or key. It says so long before anything
    // is let go of; until then what it said last holds.
    if (!place.field) {
      clearTimeout(watching);
      watching = undefined;
      control({ t: 'watchTextFocus', on: true, look: true });
    }
    const mine = { place, text: '' };
    take = mine;
    onListening(true);
    try {
      mine.session = (how === 'there' ? there.listen : listen)({
        language: language(), local: how === 'local', words: settings.words, phrases: how === 'local' ? settings.words : undefined,
        onText: (text) => { mine.text = text; render(); },
        onFail: (code) => failed(mine, code),
      });
    } catch (e) {
      take = undefined;
      hold.cancel();
      onListening(false);
      log('warn', `dictation: ${e.message ?? e}`);
      say('Couldn’t start dictation', 'error');
    }
  }

  function failed(mine, code) {
    log('warn', `dictation: ${code}`);
    mine.failed = WHY[code] ?? 'Dictation didn’t work this time. Try again.';
    // Not there after all: look again next time.
    if (code === 'service-not-allowed' || code === 'language-not-supported' || code === 'there') how = undefined;
    if (take === mine) stop(undefined, mine.failed);
  }

  /** As if it never was. */
  function discard() {
    if (!take) return;
    const mine = take;
    take = undefined;
    drop(mine);
  }
  function drop(mine) {
    mine.session?.drop();
    rest();
    onListening(Boolean(take && take !== mine));
  }

  /** Watching costs the computer a little, so not for longer than someone's dictating. */
  function rest() {
    clearTimeout(watching);
    watching = setTimeout(() => { if (!take && !ending && online) unwatch(); }, WATCH_MS);
  }

  /** Let go: what's left settles, and it's written. */
  function end() {
    if (!take) return;
    const mine = take;
    const mineEra = era;
    take = undefined;
    ending = mine;
    const finished = mine.session.finish();
    onListening(false);
    last = last.then(async () => {
      mine.text = await finished;
      if (ending === mine) ending = undefined;
      deliver(mine, mineEra);
      rest();
      render();
    });
  }

  const said = (mine) => written(mine.text, { language: language(), fillers: settings.fillers, words: settings.words });

  function deliver(mine, mineEra) {
    const text = said(mine);
    if (!text) {
      if (mine.failed) say(mine.failed, 'error');
      return;
    }
    const { field } = mine.place;
    if (field) {
      keep(text);
      const before = field.value.slice(0, field.selectionStart);
      field.setRangeText(after([...before].at(-1), text), field.selectionStart, field.selectionEnd, 'end');
      field.dispatchEvent(new Event('input', { bubbles: true }));
      return;
    }
    if (secret) return say(SECRET);
    keep(text);
    if (mineEra !== era || !online) return say(stopped(online ? 'Glass was left' : 'The connection was lost'));
    input.write(after(tail, text));
    tail = [...text].at(-1);
    log('info', 'dictated', { length: text.length });
    if (settings.enter) {
      // Sent, most likely: there's nothing to take back.
      input.write('\n');
      tail = undefined;
    } else {
      clearUndo();
      undoing = setTimeout(() => { undoing = undefined; render(); }, UNDO_MS);
    }
  }

  const SECRET = 'That’s a password field: dictation doesn’t type there';
  const stopped = (why) => `${why}. What you said is in Dictation’s history`;

  /** Stopped by something else. What was understood is kept, not typed: by now that may be somewhere else. */
  function stop(why, error) {
    clearTimeout(keyTimer);
    keyTimer = undefined;
    hold.cancel();
    if (take) {
      const mine = take;
      take = undefined;
      drop(mine);
      const text = said(mine);
      if (text && (mine.place.field || !secret)) {
        keep(text);
        if (why || error) say(stopped(error?.replace(/\.$/, '') ?? why), error && 'error');
      } else if (error) say(error, 'error');
    }
    render();
  }

  // ---- Taking it back ----

  function clearUndo() {
    clearTimeout(undoing);
    undoing = undefined;
  }
  /** Something else was done there: the cursor may be anywhere, and undoing would undo that. */
  function touched() {
    tail = undefined;
    if (!undoing) return;
    clearUndo();
    render();
  }

  // ---- What was said ----

  function keep(text) {
    history = [{ text, at: Date.now(), computer: computer() }, ...history].slice(0, MOST_KEPT);
    saveHistory();
  }
  function saveHistory() {
    storage((s) => (settings.keep && history.length ? s.setItem(HISTORY_KEY, JSON.stringify(history)) : s.removeItem(HISTORY_KEY)));
  }

  // ---- What's shown ----

  const panel = document.createElement('div');
  panel.id = 'dictation';
  panel.className = 'glass hidden';
  panel.innerHTML = `<span class="waves" aria-hidden="true"><i></i><i></i><i></i><i></i><i></i></span><span class="words"></span>
    <button type="button" class="cancel" aria-label="Cancel dictation" title="Cancel"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M6 6l12 12M18 6 6 18"/></svg></button>
    <button type="button" class="finish" aria-label="Finish dictation" title="Finish"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="m5 12.5 4.5 4.5L19 7.5"/></svg></button>
    <button type="button" class="undo" aria-label="Undo dictation">Undo</button>`;
  document.body.append(panel);
  const words = panel.querySelector('.words');
  const [cancel, finish, undo] = ['.cancel', '.finish', '.undo'].map((c) => panel.querySelector(c));
  // The keyboard stays where it is.
  for (const ev of ['pointerdown', 'mousedown']) panel.addEventListener(ev, (e) => e.preventDefault());
  cancel.addEventListener('click', () => act(hold.cancel()));
  finish.addEventListener('click', () => { if (hold.locked) act(hold.toggle()); });
  undo.addEventListener('click', () => {
    if (!undoing || !online) return;
    clearUndo();
    tail = undefined;
    input.undo();
    render();
  });

  function render() {
    const shown = take ?? ending;
    panel.classList.toggle('hidden', !shown && !undoing);
    panel.dataset.state = take ? 'on' : shown ? 'ending' : 'typed';
    const away = Boolean(take && hold.away);
    panel.classList.toggle('dim', away || !shown?.text);
    panel.classList.toggle('hearing', Boolean(take && !away));
    words.textContent = !shown ? 'Typed' : away ? 'Let go to cancel' : shown.text || (take ? 'Listening…' : 'One moment…');
    // The newest words are the ones to see.
    words.scrollTop = words.scrollHeight;
    for (const b of [cancel, finish]) b.classList.toggle('hidden', !take || !hold.locked);
    undo.classList.toggle('hidden', Boolean(shown) || !undoing);
    for (const b of buttons) {
      setPressed(b, Boolean(take));
      b.classList.toggle('dictating', Boolean(take));
    }
  }

  // ---- The buttons ----

  /** `button` is for holding: a finger's taps and slides, a mouse's clicks, and a keyboard's presses. */
  function attach(button, place = () => ({})) {
    buttons.add(button);
    if (button.closest('ui-toggle')) onPress(button, () => {}); // shows what's so, not what was pressed
    let from;
    let unready = false;
    const clear = (e) => { if (e.cancelable) e.preventDefault(); };
    button.addEventListener('mousedown', clear); // the focus stays where the words go
    button.addEventListener('contextmenu', clear);
    button.addEventListener('pointerdown', (e) => {
      if (e.button) return;
      clear(e);
      unready = !ready();
      if (unready) return;
      try { button.setPointerCapture(e.pointerId); } catch {}
      from = { id: e.pointerId, x: e.clientX, y: e.clientY };
      clearTimeout(waiting);
      act(hold.down(performance.now()), place());
    });
    button.addEventListener('pointermove', (e) => {
      if (from?.id !== e.pointerId) return;
      const was = hold.away;
      hold.moved(e.clientX - from.x, e.clientY - from.y);
      if (was !== hold.away) render();
    });
    button.addEventListener('pointerup', (e) => {
      if (unready) {
        unready = false;
        return makeReady();
      }
      if (from?.id !== e.pointerId) return;
      from = undefined;
      if (e.pointerType === 'mouse' && hold.keep(performance.now())) return render();
      act(hold.up(performance.now()));
    });
    button.addEventListener('pointercancel', (e) => {
      if (from?.id !== e.pointerId) return;
      from = undefined;
      if (!hold.locked) act(hold.cancel());
    });
    button.addEventListener('click', (e) => {
      // Not from a pointer: a keyboard, a screen reader, or the toolbar's own menu.
      if (e.detail === 0) {
        if (ready()) act(hold.toggle(), place());
        else makeReady();
      }
    });
  }

  // ---- A real keyboard: a key that's held to talk ----

  let keyTimer;
  let keyDown = false;
  let keyChord = false;
  const localField = () => document.activeElement?.matches?.('#chats-compose textarea, .chat-form input') ? { field: document.activeElement } : {};
  addEventListener('keydown', (e) => {
    if (!settings.key || !settings.used || !supported || !online) return;
    if (e.code === settings.key) {
      e.preventDefault();
      e.stopImmediatePropagation();
      if (e.repeat || keyDown) return;
      keyDown = true;
      if (!ready()) return;
      // The tap that ends it, or the second one that keeps it on.
      if (hold.locked || hold.tapped) {
        clearTimeout(waiting);
        return act(hold.down(performance.now()), localField());
      }
      const place = localField();
      keyTimer = setTimeout(() => {
        keyTimer = undefined;
        act(hold.down(performance.now()), place);
      }, KEY_DELAY_MS);
      return;
    }
    // With another key it's only a modifier, as an @ needs on many keyboards.
    if (!keyDown || keyChord) return;
    if (keyTimer) {
      clearTimeout(keyTimer);
      keyTimer = undefined;
    } else if (hold.state === 'held' && performance.now() - hold.since < 1000) {
      act(hold.cancel());
    } else {
      return;
    }
    keyChord = true;
    input.holdKey(settings.key, true);
  }, true);
  addEventListener('keyup', (e) => {
    if (e.code !== settings.key || !keyDown) return;
    keyDown = false;
    e.preventDefault();
    e.stopImmediatePropagation();
    if (keyChord) {
      keyChord = false;
      return input.holdKey(settings.key, false);
    }
    if (!keyTimer) {
      if (!ready()) return makeReady();
      return act(hold.up(performance.now()));
    }
    clearTimeout(keyTimer);
    keyTimer = undefined;
    act(hold.tap(performance.now()), localField());
    // A stray press of a key says nothing.
    wait(false);
  }, true);
  addEventListener('blur', () => {
    if (keyChord) input.holdKey(settings.key, false);
    keyDown = keyChord = false;
    if (keyTimer) { clearTimeout(keyTimer); keyTimer = undefined; }
  });
  // Anything done on the computer's screen, or typed there.
  document.getElementById('screens').addEventListener('pointerdown', touched, true);
  addEventListener('keydown', (e) => { if (e.code !== settings.key) touched(); });
  document.getElementById('keys').addEventListener('beforeinput', touched);
  document.addEventListener('visibilitychange', () => {
    // Nothing listens on a page that's put away, and nothing is typed by it.
    if (document.visibilityState !== 'hidden') return;
    if (take || ending) era++;
    stop('Glass was left');
  });

  // ---- Settings ----

  let sheet;
  function build() {
    const dialog = document.createElement('ui-dialog');
    dialog.innerHTML = `
      <ui-dialog-content id="dictation-setup" initial-focus="content" aria-labelledby="dictation-title" hidden>
        <h2 id="dictation-title">Dictation</h2>
        <p>Hold the microphone, speak, and let go: it’s typed on the computer. Tap it twice to keep it on.</p>
        <div class="fields">
          <label>Language <select name="language"></select></label>
          <label class="where">Understood by <select name="where"></select></label>
          <label class="key">Key to hold <select name="key"></select></label>
          <label>Remove “um” and “uh” <input type="checkbox" name="fillers"></label>
          <label>Press Return after <input type="checkbox" name="enter"></label>
          <label>Keep history on this device <input type="checkbox" name="keep"></label>
          <label class="online">Online dictation <input type="checkbox" name="online"></label>
        </div>
        <label class="own">Your words <textarea name="words" rows="2" autocapitalize="off" autocorrect="off" spellcheck="false" placeholder="Names and commands, one on each line"></textarea></label>
        <div class="past">
          <div class="head"><h3>History</h3><button type="button" class="clear">Clear</button></div>
          <input type="search" placeholder="Search" aria-label="Search history">
          <ol></ol>
          <p class="none"></p>
        </div>
        <div class="row"><ui-dialog-close><button type="button" class="done">Done</button></ui-dialog-close></div>
      </ui-dialog-content>`;
    document.body.append(dialog);
    const $ = (sel) => dialog.querySelector(sel);
    const own = navigator.language;
    $('[name=language]').append(new Option(`This device’s (${nameOf(own)})`, ''), ...LANGUAGES.map((l) => new Option(nameOf(l), l)).sort((a, b) => a.text.localeCompare(b.text)));
    $('[name=key]').append(...KEYS.map(([code, name]) => new Option(name, code)));
    for (const name of ['language', 'where', 'key', 'fillers', 'enter', 'keep', 'online']) {
      const el = $(`[name=${name}]`);
      el.addEventListener('change', () => {
        settings[name] = el.type === 'checkbox' ? el.checked : el.value;
        save();
        if (name === 'language' || name === 'online' || name === 'where') {
          how = undefined;
          if (online && settings.used) setUp({ ask: false });
        }
        if (name === 'keep') saveHistory();
      });
    }
    $('[name=words]').addEventListener('change', (e) => {
      settings.words = [...new Set(e.target.value.split('\n').map((w) => w.trim().slice(0, 60)).filter(Boolean))].slice(0, MOST_WORDS);
      save();
    });
    const search = $('[type=search]');
    const list = () => {
      const q = search.value.trim().toLocaleLowerCase();
      const found = history.filter((h) => h.text.toLocaleLowerCase().includes(q));
      $('ol').replaceChildren(...found.map((h) => {
        const li = document.createElement('li');
        li.innerHTML = '<button type="button" class="copy" title="Copy"><span class="said"></span><span class="when"></span></button><button type="button" class="delete" aria-label="Delete" title="Delete">×</button>';
        li.querySelector('.said').textContent = h.text;
        const when = li.querySelector('.when');
        when.textContent = `${h.computer} · ${new Date(h.at).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })}`;
        li.querySelector('.copy').addEventListener('click', () => navigator.clipboard.writeText(h.text).then(() => { when.textContent = 'Copied'; }, () => { when.textContent = 'Couldn’t copy'; }));
        li.querySelector('.delete').addEventListener('click', () => {
          history = history.filter((x) => x !== h);
          saveHistory();
          list();
        });
        return li;
      }));
      $('.none').textContent = found.length ? '' : history.length ? 'Nothing found' : 'What you dictate shows up here, to copy.';
      search.classList.toggle('hidden', history.length < 5);
      $('.clear').classList.toggle('hidden', !history.length);
    };
    search.addEventListener('input', list);
    $('.clear').addEventListener('click', () => {
      history = [];
      saveHistory();
      list();
    });
    return {
      open() {
        $('[name=where]').replaceChildren(new Option('Automatic', ''), new Option('This device', 'device'), new Option(computer(), 'computer'));
        $('.where').classList.toggle('hidden', !Recognition || !canThere());
        for (const name of ['language', 'where', 'key']) $(`[name=${name}]`).value = settings[name];
        for (const name of ['fillers', 'enter', 'keep', 'online']) $(`[name=${name}]`).checked = settings[name];
        $('[name=words]').value = settings.words.join('\n');
        $('.key').classList.toggle('hidden', matchMedia('(hover: none)').matches);
        $('.online').classList.toggle('hidden', !settings.online);
        search.value = '';
        list();
        dialog.open = true;
      },
    };
  }

  render();
  return {
    /** Whether this browser can do it at all (a page over plain http can't). */
    supported,
    /** Whether it can now: Firefox needs a computer that does the listening. */
    get usable() { return online; },
    icon: MIC,
    attach,
    openSettings() {
      sheet ??= build();
      sheet.open();
    },
    /** Welcomed by a computer. `can`: whether this viewer may type there; `listens`: it understands speech. */
    connected(can, listens) {
      era++;
      theyCan = Boolean(listens);
      how = undefined;
      online = supported && can && Boolean(Recognition || canThere());
      for (const b of buttons) b.classList.toggle('hidden', !online);
      secret = false;
      tail = undefined;
      // Whoever dictates finds it ready.
      if (online && settings.used) setUp({ ask: false });
    },
    disconnected() {
      if (!online) return;
      era++;
      online = false;
      touched();
      stop('The connection was lost');
    },
    /** What the computer understood. */
    heard: (msg) => there.heard(msg),
    /** The computer says whether its keyboard is in a password field. */
    focus(isSecret) {
      secret = Boolean(isSecret);
      if (!secret || !take || take.place.field) return;
      act(hold.cancel());
      say(SECRET);
    },
  };
}
