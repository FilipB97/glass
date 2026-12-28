// An iPhone's keyboard corrects and suggests words only in a field that keeps what was typed.
// So on-screen typing goes into the hidden field and stays there, and each change to it is
// repeated on the computer: characters erased from the end, then what replaces them. Letters
// still go one by one, as they're typed.
//
// That's only right while the computer's cursor is where the typing left it. Whatever may have
// moved it (a tap, an arrow, Return, a paste) calls `forget`, and nothing before that is touched.

// What the field starts with. Empty, it would look like the start of a sentence, and iOS would
// press Shift for the first letter, of a password too.
const START = ', ';
// Plenty for the keyboard to go by, and little to compare on every key.
const KEPT_MAX = 1000;

const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
// As one press of Delete takes them: "ś" or a family emoji is one.
const characters = (text) => Array.from(segmenter.segment(text), (s) => s.segment);

/** What makes `before` into `after` with the cursor at its end: characters to erase, then text to type. */
export function change(before, after) {
  const was = characters(before);
  const now = characters(after);
  let same = 0;
  while (same < was.length && was[same] === now[same]) same++;
  return { erase: was.length - same, type: now.slice(same).join('') };
}

/**
 * @param field       the hidden text field
 * @param keyboardUp  whether the phone's own keyboard is on the screen
 * @param type        types text on the computer
 * @param erase       presses Delete there
 * @param enter       presses Return there
 */
export function createPhoneTyping({ field, keyboardUp, type, erase, enter }) {
  let on = false;
  let secret = false; // the computer's cursor is in a password field
  let sent = START; // what the computer has of the field

  const active = () => on && !secret && document.activeElement === field && keyboardUp();
  const cursorToEnd = () => field.setSelectionRange(field.value.length, field.value.length);

  function forget() {
    if (!on) return;
    sent = START;
    if (field.value === START) return;
    field.value = START;
    if (document.activeElement === field) cursorToEnd();
  }

  function repeat() {
    const { erase: gone, type: added } = change(sent, field.value);
    for (let i = 0; i < gone; i++) erase();
    type(added);
    sent = field.value;
    if (!sent.startsWith(START) || (sent.length > KEPT_MAX && sent.endsWith(' '))) forget();
  }

  field.addEventListener('focus', () => { if (on) cursorToEnd(); });
  field.addEventListener('blur', forget);
  field.addEventListener('input', (e) => { if (active() && !e.isComposing) repeat(); });

  return {
    active,
    forget,
    repeat,
    /** A key whose effect on the field is what counts. Any other may move the computer's cursor. */
    takes(e) {
      if (!active()) return false;
      const text = [...(e.key ?? '')].length === 1 || e.key === 'Backspace' || e.key === 'Enter';
      if (text && !e.ctrlKey && !e.metaKey && !e.altKey) return true;
      forget();
      return false;
    },
    /** A change about to be made to the field; false when it's been dealt with instead. */
    allows(e) {
      if (e.inputType === 'insertLineBreak' || e.inputType === 'insertParagraph') {
        enter();
        forget();
        return false;
      }
      // Nothing typed since `forget`: what's erased is only on the computer.
      if (e.inputType.startsWith('delete') && field.value === START) {
        erase();
        return false;
      }
      return true;
    },
    setOn(value) {
      on = value;
      field.setAttribute('autocorrect', on ? 'on' : 'off');
      field.setAttribute('autocapitalize', on ? 'sentences' : 'off');
      field.setAttribute('spellcheck', String(on));
      field.value = on ? START : '';
      sent = START;
    },
    setSecret(value) {
      if (value === secret) return;
      secret = value;
      forget();
    },
  };
}
