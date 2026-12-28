// Dictation's rules (web/spoken.js): the same cases as the iPhone app's (DictationTests.swift).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Hold, after, ownWords, withoutFillers, written } from '../../web/spoken.js';

test('held and let go it is typed', () => {
  const h = new Hold();
  assert.equal(h.down(10_000), 'start');
  assert.equal(h.down(10_100), undefined);
  assert.equal(h.up(11_000), 'finish');
  assert.equal(h.state, 'idle');
});

test('a short press is nothing and says how; two taps keep it on until the next', () => {
  const h = new Hold();
  assert.equal(h.down(10_000), 'start');
  assert.equal(h.up(10_100), 'discard');
  assert.equal(h.waited(), 'hint');
  assert.equal(h.waited(), undefined);
  h.down(20_000);
  h.up(20_100);
  assert.equal(h.down(20_300), 'start');
  assert.ok(h.locked);
  assert.equal(h.up(20_400), undefined);
  assert.equal(h.waited(), undefined);
  assert.equal(h.down(30_000), 'finish');
  assert.equal(h.up(30_100), undefined);
  h.down(40_000);
  h.up(40_100);
  h.down(40_600);
  assert.ok(!h.locked, 'two slow taps are two taps');
});

test('slid away it never was', () => {
  const h = new Hold();
  h.down(10_000);
  h.moved(0, -90);
  assert.ok(h.away);
  h.moved(0, -20);
  assert.ok(!h.away);
  h.moved(-90, 0);
  assert.equal(h.up(12_000), 'discard');
  assert.ok(!h.tapped);
});

test('a click starts and stops it; a key\'s taps', () => {
  const h = new Hold();
  assert.equal(h.toggle(), 'start');
  assert.equal(h.toggle(), 'finish');
  assert.equal(h.cancel(), undefined);
  h.toggle();
  assert.equal(h.cancel(), 'discard');
  assert.equal(h.tap(1000), undefined);
  assert.equal(h.tap(1200), 'start');
  assert.equal(h.tap(5000), 'finish');
});

for (const [heard, says] of [
  ['Um, so I think it works.', 'So I think it works.'],
  ['I, uh, think so.', 'I think so.'],
  ['It is, um, um, good', 'It is good'],
  ['First, uh think', 'First, think'],
  ['I was there, um.', 'I was there.'],
  ['Um.', ''],
  ['Done. Uh, next one', 'Done. Next one'],
  ['Done. Um. Next one', 'Done. Next one'],
  ['so uhm okay', 'so okay'],
  ['Uhh... okay', 'Okay'],
  ['The umbrella and the drummer hum', 'The umbrella and the drummer hum'],
  ["Uh-huh, that's Uh-oh", "Uh-huh, that's Uh-oh"],
  ['Go to um.edu or ~/um', 'Go to um.edu or ~/um'],
  ['The UM campus', 'The UM campus'],
  ['maximum, minimum, um', 'maximum, minimum'],
  ['👩‍💻 um yes', '👩‍💻 yes'],
  ['one\num, two', 'one\ntwo'],
  ['', ''],
]) test(`fillers: ${JSON.stringify(heard)}`, () => assert.equal(withoutFillers(heard, 'en-US'), says));

test('other languages keep their words', () => {
  assert.equal(withoutFillers('Um acht Uhr, er kommt um neun', 'de-DE'), 'Um acht Uhr, er kommt um neun');
  assert.equal(withoutFillers('Das ist, äh, gut', 'de'), 'Das ist gut');
  assert.equal(withoutFillers('Um dia, um carro', 'pt-BR'), 'Um dia, um carro');
  assert.equal(withoutFillers('Eh, qué tal', 'es-ES'), 'Eh, qué tal');
  assert.equal(withoutFillers('Euh, je pense', 'fr-FR'), 'Je pense');
  assert.equal(withoutFillers('um 株式会社', 'ja-JP'), 'um 株式会社');
});

test('their own words are spelled their way', () => {
  const words = ['GlassDesk', 'kubectl', 'gh-cli', 'Zoë', 'C'];
  assert.equal(ownWords('Restart glass desk, then Kubectl get pods', words), 'Restart GlassDesk, then kubectl get pods');
  assert.equal(ownWords("use GH CLI and zoe's glassdesk.", words), "use gh-cli and Zoë's GlassDesk.");
  assert.equal(ownWords('glasses on the desk, c and C', words), 'glasses on the desk, c and C');
  assert.equal(ownWords('glass, desk', words), 'glass, desk');
  assert.equal(ownWords('nothing to do', []), 'nothing to do');
  assert.equal(written(' Um, open glass desk ', { language: 'en-GB', words }), 'Open GlassDesk');
  assert.equal(written('Um, yes', { language: 'en', fillers: false }), 'Um, yes');
});

test('one after another', () => {
  for (const [before, text, says] of [['d', 'Next', ' Next'], ['.', 'Next', ' Next'], [undefined, 'Next', 'Next'], ['\n', 'Next', 'Next'], [' ', 'Next', 'Next'], ['d', ', and', ', and'], ['(', 'Next', 'Next'], ['。', '次', '次'], ['😀', 'Next', ' Next']]) assert.equal(after(before, text), says);
});
