// Apple's part in the notification tests: what the test host would have sent goes to the
// simulator. `simctl push` never runs a notification extension, so each goes as ours leaves it
// (`fill` in Tools/Notifications/Shared/Mailbox.swift).
//   node ios/apple.mjs <host:port> <simulator>
import { execFileSync } from 'node:child_process';

const [host, sim] = process.argv.slice(2);
let sent = 0;
for (;;) {
  await new Promise((r) => setTimeout(r, 300));
  const { records } = await fetch(`http://${host}/test/records?kind=push`).then((r) => r.json()).catch(() => ({}));
  if (!records) continue;
  // Fewer than before: another host, started since.
  if (records.length < sent) sent = 0;
  for (const { endpoint, payload, key } of records.slice(sent)) {
    // The UI tests' made-up token; others have no app behind them.
    if (!endpoint.endsWith('?to=test-' + 'ab'.repeat(32))) continue;
    const { title, body, tag, data } = payload.notification;
    const answer = data.answer;
    const input = JSON.stringify({
      aps: {
        alert: { title, subtitle: 'Studio', body },
        sound: 'default',
        'interruption-level': data.kind === 'ask' ? 'time-sensitive' : 'active',
        ...(answer && { category: `answer.${answer.what}` }),
      },
      computer: key,
      tag,
      ...(answer && { what: answer.what, id: String(answer.id) }),
    });
    try { execFileSync('xcrun', ['simctl', 'push', sim, 'dev.glassdesk.app', '-'], { input }); } catch (e) { console.error(String(e)); }
  }
  sent = records.length;
}
