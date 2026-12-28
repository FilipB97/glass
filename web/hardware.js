// What the computer is made of and what's plugged into it (owner only), in a panel over the
// screen: what's wrong first, then everything there is, and a page for each device. The host
// reads it while the panel is open and says when something changes ({t: 'hardware'}); its
// words are shown as they come, so what this page hasn't heard of shows too.

const $ = (id) => document.getElementById(id);

// Drawn on 24 × 24, in lines. What isn't here is a plain plug.
const DRAWN = {
  computer: 'M4 5h16v10H4zM2 19h20M9 15v4M15 15v4',
  laptop: 'M5 5h14v10H5zM2 19h20',
  chip: 'M7 7h10v10H7zM10 2v3M14 2v3M10 19v3M14 19v3M2 10h3M2 14h3M19 10h3M19 14h3',
  memory: 'M3 7h18v9H3zM7 10v3M11 10v3M15 10v3M6 16v3M10 16v3M14 16v3M18 16v3',
  battery: 'M3 8h15v8H3zM21 11v2M6 11v2M9 11v2',
  adapter: 'M13 3 5 14h6l-1 7 8-11h-6z',
  heat: 'M10 13.5V5a2 2 0 0 1 4 0v8.5a4 4 0 1 1-4 0z',
  fan: 'M12 12c-1-4 0-8 3-8s3 5-3 8zM12 12c4-1 8 0 8 3s-5 3-8-3zM12 12c1 4 0 8-3 8s-3-5 3-8zM12 12c-4 1-8 0-8-3s5-3 8 3z',
  drive: 'M4 13h16v6H4zM4 13l3-8h10l3 8M16 16h1',
  display: 'M3 4h18v12H3zM8 20h8M12 16v4',
  hub: 'M12 4v6M12 10H6v5M12 10h6v5M12 10v5M4 15h4v4H4zM10 15h4v4h-4zM16 15h4v4h-4z',
  keyboard: 'M3 7h18v10H3zM7 10h0M11 10h0M15 10h0M7 14h10',
  mouse: 'M12 3a5 5 0 0 1 5 5v8a5 5 0 0 1-10 0V8a5 5 0 0 1 5-5zM12 7v3',
  headphones: 'M4 16v-3a8 8 0 0 1 16 0v3M4 14h3v6H4zM17 14h3v6h-3z',
  gamepad: 'M7 7h10a5 5 0 0 1 4 8c-1 3-4 3-5 0H8c-1 3-4 3-5 0a5 5 0 0 1 4-8zM8 10v3M6.5 11.5h3M16 11h0',
  printer: 'M7 9V3h10v6M4 9h16v8H4zM7 14h10v7H7z',
  camera: 'M3 7h12v10H3zM15 11l6-3v8l-6-3',
  wifi: 'M2 9a15 15 0 0 1 20 0M5.5 12.5a10 10 0 0 1 13 0M9 16a5 5 0 0 1 6 0M12 19.5h0',
  ethernet: 'M5 5h14v14H5zM9 19v-5h6v5M9 8v2M12 8v2M15 8v2',
  sound: 'M4 9h4l5-4v14l-5-4H4zM16.5 9a4 4 0 0 1 0 6M19 6.5a8 8 0 0 1 0 11',
  microphone: 'M12 3a3 3 0 0 1 3 3v5a3 3 0 0 1-6 0V6a3 3 0 0 1 3-3zM6 11a6 6 0 0 0 12 0M12 17v4',
  bluetooth: 'M7 7l10 10-5 4V3l5 4L7 17',
  usb: 'M9 3v5M15 3v5M6 8h12v4a6 6 0 0 1-12 0zM12 18v3',
};
const SAME = { external: 'drive', volume: 'drive', graphics: 'chip', card: 'chip', input: 'keyboard', thunderbolt: 'adapter', sensor: 'heat' };

function icon(kind) {
  const NS = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(NS, 'svg');
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('aria-hidden', 'true');
  const path = document.createElementNS(NS, 'path');
  path.setAttribute('d', DRAWN[SAME[kind] ?? kind] ?? DRAWN.usb);
  svg.append(path);
  return svg;
}

function el(tag, className, ...inside) {
  const e = document.createElement(tag);
  if (className) e.className = className;
  e.append(...inside.filter(Boolean));
  return e;
}

/** Everything in a report by its id, with what it's in. */
export function index(report) {
  const all = new Map();
  const walk = (items) => {
    for (const i of items ?? []) {
      if (!all.has(i.id)) all.set(i.id, i);
      walk(i.items);
    }
  };
  for (const s of report?.sections ?? []) walk(s.items);
  return all;
}

/** Opened from the … menu: `onAvailable(on)` says whether it's there. */
export function createHardware({ control, toast = () => {}, onAvailable = () => {} }) {
  const panel = $('hardware');
  const body = $('hardware-body');
  const title = $('hardware-title');
  const back = $('hardware-back');
  let available = false;
  let watching = false;
  let report;
  let all = new Map();
  let shown; // the device whose page is open, by id
  let from = 0; // where the list was before

  const isOpen = () => !panel.classList.contains('hidden');

  /** The computer only reads it while someone looks. */
  function watch() {
    const on = available && isOpen() && !document.hidden;
    if (on === watching) return;
    watching = on;
    control({ t: 'hardware', on });
  }

  function bar(level) {
    const track = el('span', 'hw-level');
    track.setAttribute('aria-hidden', 'true');
    const fill = el('span');
    fill.style.transform = `scaleX(${Math.min(1, Math.max(0, level))})`;
    track.append(fill);
    return track;
  }

  function row(item) {
    const slow = report.problems.find((p) => p.item === item.id);
    const b = el('button', 'hw-row', icon(item.kind), el('span', 'hw-text', el('span', 'hw-name', item.name), item.detail && el('span', 'hw-detail', item.detail), item.level != null && bar(item.level)));
    b.type = 'button';
    b.dataset.id = item.id;
    if (item.speed) b.append(el('span', slow ? 'hw-speed slow' : 'hw-speed', item.speed.now));
    b.addEventListener('click', () => show(item.id));
    const li = el('li', '', b);
    if (item.items?.length) li.append(el('ul', '', ...item.items.map(row)));
    return li;
  }

  function problem(p, link) {
    const text = [el('strong', '', p.text), el('span', '', p.try)];
    if (!link || !all.has(p.item)) return el('div', p.bad ? 'hw-problem bad' : 'hw-problem', ...text);
    const b = el('button', p.bad ? 'hw-problem bad' : 'hw-problem', ...text);
    b.type = 'button';
    b.dataset.id = `problem-${p.id}`;
    b.addEventListener('click', () => show(p.item));
    return b;
  }

  function list() {
    const out = [];
    if (report.problems.length) {
      out.push(...report.problems.map((p) => problem(p, true)));
    } else {
      out.push(el('p', 'hw-fine', 'No problems found.'));
    }
    for (const s of report.sections) out.push(el('section', '', el('h3', '', s.title), el('ul', 'hw-list', ...s.items.map(row))));
    return out;
  }

  function page(item) {
    const out = [el('div', 'hw-head', icon(item.kind), el('div', '', el('h2', '', item.name), item.detail && el('p', '', item.detail)))];
    if (item.level != null) out.push(bar(item.level));
    out.push(...report.problems.filter((p) => p.item === item.id).map((p) => problem(p, false)));
    const facts = [...(item.speed ? [{ name: 'Speed now', value: item.speed.now }] : []), ...(item.speed?.best ? [{ name: 'Could be', value: item.speed.best }] : []), ...(item.facts ?? [])];
    if (facts.length) out.push(el('dl', 'hw-facts', ...facts.map((f) => el('div', '', el('dt', '', f.name), el('dd', '', f.value)))));
    if (item.items?.length) out.push(el('section', '', el('h3', '', item.kind === 'hub' || item.kind === 'thunderbolt' ? 'Plugged into it' : 'Part of it'), el('ul', 'hw-list', ...item.items.map(row))));
    return out;
  }

  /** Draws it all again, with the keyboard and the scroll where they were. */
  function render() {
    // Unplugged while its page was open: back to the list.
    if (shown && report && !all.has(shown)) shown = undefined;
    const item = shown && all.get(shown);
    const at = body.scrollTop;
    // What had the keyboard and is about to go: it mustn't end up with the computer.
    const focused = document.activeElement;
    const losing = body.contains(focused) || (focused === back && !item);
    const held = focused?.dataset?.id;
    title.textContent = item ? item.name : 'Hardware';
    back.classList.toggle('hidden', !item);
    body.setAttribute('aria-busy', String(!report));
    body.replaceChildren(...(report ? (item ? page(item) : list()) : [el('p', 'hw-fine', 'Reading the hardware…')]));
    body.scrollTop = at;
    if (losing) ([...body.querySelectorAll('[data-id]')].find((e) => e.dataset.id === held) ?? body).focus({ preventScroll: true });
  }

  function show(id) {
    from = shown ? from : body.scrollTop;
    shown = id;
    render();
    body.scrollTop = 0;
    back.focus({ preventScroll: true });
  }

  function goBack() {
    const was = shown;
    shown = undefined;
    render();
    body.scrollTop = from;
    ([...body.querySelectorAll('.hw-row')].find((e) => e.dataset.id === was) ?? body).focus({ preventScroll: true });
  }

  function open() {
    if (!available) return;
    panel.classList.remove('hidden');
    shown = undefined;
    render();
    watch();
    body.focus({ preventScroll: true });
  }

  function close() {
    panel.classList.add('hidden');
    watch();
    // Old news next time: it's read again then.
    report = undefined;
    if (panel.contains(document.activeElement)) document.activeElement.blur();
  }

  back.addEventListener('click', goBack);
  $('hardware-close').addEventListener('click', close);
  $('hardware-again').addEventListener('click', () => control({ t: 'hardware', on: true }));
  // Keys here aren't for the computer.
  panel.addEventListener('keydown', (e) => {
    e.stopPropagation();
    if (e.key !== 'Escape') return;
    e.preventDefault();
    if (shown) goBack();
    else {
      close();
      $('btn-more').focus({ preventScroll: true });
    }
  });
  panel.addEventListener('keyup', (e) => e.stopPropagation());
  document.addEventListener('visibilitychange', watch);

  return {
    open,
    /** A new session, maybe with another computer: it knows nothing of the one before. */
    setAvailable(on) {
      available = on;
      onAvailable(on);
      watching = false;
      report = undefined;
      if (!on) return isOpen() && close();
      if (isOpen()) {
        render();
        watch();
      }
    },
    onMessage(msg) {
      // One more can be on its way after it closed.
      if (!isOpen()) return;
      report = msg.report;
      all = index(report);
      render();
      for (const c of msg.changes ?? []) toast({ text: `${c.name} ${c.on ? 'connected' : 'disconnected'}` });
    },
  };
}
