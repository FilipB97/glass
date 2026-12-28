// What a correction on the phone becomes on the computer (web/phone-typing.js).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { change } from '../../web/phone-typing.js';

test('typing on adds, and nothing is erased', () => {
  assert.deepEqual(change('the ca', 'the cat'), { erase: 0, type: 't' });
  assert.deepEqual(change('', 'swiped '), { erase: 0, type: 'swiped ' });
  assert.deepEqual(change('same', 'same'), { erase: 0, type: '' });
});

test('a corrected word is erased back to where it differs', () => {
  assert.deepEqual(change('Prosze teh', 'Prosze the'), { erase: 2, type: 'he' });
  assert.deepEqual(change('prosze', 'proszę'), { erase: 1, type: 'ę' });
  assert.deepEqual(change('wiadomosc', 'wiadomość'), { erase: 2, type: 'ść' });
});

test('deleting a character, a word, or everything', () => {
  assert.deepEqual(change('cat ', 'cat'), { erase: 1, type: '' });
  assert.deepEqual(change('one two', 'one '), { erase: 3, type: '' });
  assert.deepEqual(change('gone', ''), { erase: 4, type: '' });
});

test('one press of Delete takes a whole character, however it is written', () => {
  assert.deepEqual(change('ok 👨‍👩‍👧', 'ok '), { erase: 1, type: '' });
  assert.deepEqual(change('🇵🇱', ''), { erase: 1, type: '' });
  assert.deepEqual(change('👍', '👍🏽'), { erase: 1, type: '👍🏽' });
});

test('a change in the middle types the rest again, since the computer\'s cursor is at the end', () => {
  assert.deepEqual(change('red cat', 'red big cat'), { erase: 3, type: 'big cat' });
});
