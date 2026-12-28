#!/usr/bin/env node
// A stand-in for Claude Code's stream-json mode (GLASS_CLAUDE_PATH), for chats.spec.mjs:
// answers `initialize` with a signed-in account; a message makes it stream a reply, ask
// to run a command, and finish once that's answered.

import readline from 'node:readline';

const say = (m) => process.stdout.write(`${JSON.stringify(m)}\n`);
const session = 'fake-session';
let started = false;

/** A long answer, streamed as the real one does: steps, headings, lists, code and a table. */
async function guide(text) {
  const delta = (piece) => say({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: piece } }, parent_tool_use_id: null });
  const step = (id, name, input, content) => {
    say({ type: 'assistant', message: { content: [{ type: 'tool_use', id, name, input }] }, parent_tool_use_id: null });
    say({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: id, content, is_error: false }] }, parent_tool_use_id: null });
  };
  step('g1', 'Read', { file_path: '/project/README.md' }, '# Garden\nWaters the plants.');
  step('g2', 'Grep', { pattern: 'schedule', path: '/project/src' }, 'src/timer.js:12');
  step('g3', 'Bash', { command: 'npm test' }, '12 passing');
  const part = [
    '## How the timer works', '', 'The timer checks the **soil** every hour, and opens the valve with `water()` when it’s dry:', '',
    '```js', 'export function check(soil) {', '  if (soil.moisture < 0.3) water({ minutes: 5 });', '}', '```', '',
    '- Dry soil gets five minutes', '- Rain in the forecast skips a day', '  - Set `skipRain` to turn that off', '',
    '| Plant | Every |', '| --- | --- |', '| Basil | 1 day |', '| Cactus | 14 days |', '', '1. Open `config.json`', '2. Set `schedule`', '',
  ].join('\n');
  const parts = Number(text.match(/\d+/)?.[0] ?? 1);
  const all = Array.from({ length: parts }, () => part).join('\n');
  for (let i = 0; i < all.length; i += 12) {
    delta(all.slice(i, i + 12));
    await new Promise((r) => setTimeout(r, 8));
  }
  say({ type: 'assistant', message: { content: [{ type: 'text', text: all }] }, parent_tool_use_id: null });
  say({ type: 'result', subtype: 'success', is_error: false, duration_ms: 14200, session_id: session });
}

readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const m = JSON.parse(line);
  if (m.type === 'control_request' && m.request.subtype === 'initialize') {
    say({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: {
      claude_code_version: '9.9.9',
      account: { email: 'test@example.com', subscriptionType: 'Claude Max', apiProvider: 'firstParty' },
      models: [{ value: 'default', displayName: 'Default (recommended)' }, { value: 'haiku', displayName: 'Haiku' }],
    } } });
  } else if (m.type === 'control_request' && m.request.subtype === 'get_usage') {
    say({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: {
      rate_limits: { five_hour: { utilization: 12, resets_at: '2026-12-04T20:00:00Z' }, seven_day: { utilization: 51, resets_at: '2026-12-08T00:00:00Z' } },
    } } });
  } else if (m.type === 'control_request' && m.request.mode === 'bypassPermissions' && !process.argv.includes('--allow-dangerously-skip-permissions')) {
    // As the real one: full access only if it was allowed at launch.
    say({ type: 'control_response', response: { subtype: 'error', request_id: m.request_id, error: 'Cannot set permission mode to bypassPermissions because the session was not launched with --dangerously-skip-permissions' } });
  } else if (m.type === 'control_request' && ['set_permission_mode', 'set_model'].includes(m.request.subtype)) {
    say({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id } });
  } else if (m.type === 'control_request' && m.request.subtype === 'interrupt') {
    say({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id } });
    say({ type: 'result', subtype: 'error_during_execution', is_error: true, result: 'Interrupted', duration_ms: 10 });
  } else if (m.type === 'user') {
    if (!started) {
      started = true;
      // As the real one: the MCP servers it was given, and whether they started.
      const i = process.argv.indexOf('--mcp-config');
      const given = i > 0 ? Object.keys(JSON.parse(process.argv[i + 1]).mcpServers) : [];
      const mcp_servers = given.map((name) => ({ name, status: 'connected', source: 'dynamic' }));
      say({ type: 'system', subtype: 'init', session_id: session, model: 'claude-test-1', cwd: process.cwd(), mcp_servers });
    }
    const text = m.message.content;
    if (/^write a guide/i.test(text)) return guide(text);
    for (const piece of ['Looking ', 'into it.']) {
      say({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: piece } }, parent_tool_use_id: null });
    }
    say({ type: 'assistant', message: { content: [{ type: 'text', text: 'Looking into it.' }, { type: 'tool_use', id: 't1', name: 'Bash', input: { command: `echo ${JSON.stringify(text)}` } }] }, parent_tool_use_id: null });
    say({ type: 'control_request', request_id: 'ask-1', request: { subtype: 'can_use_tool', tool_name: 'Bash', description: 'Say it back', input: { command: `echo ${JSON.stringify(text)}` } } });
  } else if (m.type === 'control_response' && m.response.request_id === 'ask-1') {
    const allowed = m.response.response.behavior === 'allow';
    say({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 't1', content: allowed ? 'said-it-back' : m.response.response.message, is_error: !allowed }] }, parent_tool_use_id: null });
    say({ type: 'assistant', message: { content: [{ type: 'text', text: allowed ? 'All **done**, from `' + process.cwd() + '`.' : 'Okay, I won’t.' }] }, parent_tool_use_id: null });
    say({ type: 'result', subtype: 'success', is_error: false, total_cost_usd: 0.25, duration_ms: 3200, session_id: session });
  }
});
