// Verse ask at the Ask AI free allowance (task 20261209-ask-ai-free-usage-limit, step 7).
// askVerse rejects an ask_ai_limit frame as kind 'limit' (never the generic
// rate-limit copy); the overlay keeps the typed question, hides Try again,
// opens the upgrade prompt with the local reset time, and does not close
// underneath the prompt.
// Run: cd frontend && npx vitest run src/components/VerseAskAi.askAiLimit.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach, beforeAll, afterAll } from 'vitest';
import { render, screen, fireEvent, cleanup, act, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { VerseAskOverlay } from './VerseAskAi.jsx';
import UpgradeModal from './UpgradeModal.jsx';
import { askVerse, verseAskErrorCopy, VerseAskError } from '../lib/verseAsk.js';
import { getUpgradePrompt, dismissUpgradePrompt } from '../lib/upgradePrompt.js';

const prevTz = process.env.TZ;
beforeAll(() => { process.env.TZ = 'America/Los_Angeles'; });
afterAll(() => { if (prevTz === undefined) delete process.env.TZ; else process.env.TZ = prevTz; });

let sockets;
class FakeWS {
  constructor(url) { this.url = url; this.sent = []; sockets.push(this); }
  send(s) { this.sent.push(JSON.parse(s)); }
  close() { this.closed = true; }
}
beforeEach(() => {
  sockets = [];
  dismissUpgradePrompt();
  vi.stubGlobal('WebSocket', FakeWS);
});
afterEach(() => { act(() => dismissUpgradePrompt()); cleanup(); vi.restoreAllMocks(); vi.unstubAllGlobals(); });

// Shape from api/backend/interactions/ask_ai_usage.limit_frame for an ephemeral verse ask.
const limitFrame = (over = {}) => ({
  role: 'error', code: 'ask_ai_limit', agent_id: 'ask-ai', chat_id: '',
  content: "You've used today's free Ask AI allowance. It resets at 12:00 AM UTC. Subscribe for unlimited Ask AI.",
  resource: 'ask_ai', allowed: false, unlimited: false, used: 75000, limit: 75000, remaining: 0,
  resets_at: '2026-12-10T08:00:00+00:00', period: 'day', ...over,
});
const deliver = (ws, data) => act(async () => { ws.onopen?.(); ws.onmessage({ data: JSON.stringify(data) }); });
const BANNED = /too many|slow down|rate/i;

describe('askVerse + verseAskErrorCopy', () => {
  test('ask_ai_limit rejects as kind limit with the upgrade info', async () => {
    const p = askVerse({ userId: 'u1', question: 'q', verseContext: { reference: 'John 3:16', text: 't' } });
    sockets[0].onopen();
    expect(sockets[0].sent[0]).toMatchObject({ content: 'q', verse_context: { reference: 'John 3:16' } });
    sockets[0].onmessage({ data: JSON.stringify(limitFrame()) });
    const err = await p.catch(e => e);
    expect(err).toBeInstanceOf(VerseAskError);
    expect(err.kind).toBe('limit');
    expect(err.limit).toMatchObject({ resource: 'ask_ai', used: 75000, limit: 75000, period: 'day' });
    expect(sockets[0].closed).toBe(true);
  });

  test('limit copy is the allowance text with local time, never the rate-limit text', () => {
    const err = new VerseAskError('limit', 'server text', {
      resource: 'ask_ai', period: 'day', resetsAt: new Date('2026-12-10T08:00:00Z'),
    });
    const copy = verseAskErrorCopy(err);
    expect(copy).toMatch(/^You've used today's free Ask AI allowance\. It resets at 12:00\sAM\.$/);
    expect(copy).not.toMatch(/asked a lot/);
    expect(copy).not.toMatch(BANNED);
  });

  test('regression: other server errors keep their mapping', async () => {
    expect(verseAskErrorCopy(new VerseAskError('server', 'Too many messages. Slow down.'))).toMatch(/asked a lot/);
    const p = askVerse({ userId: 'u1', question: 'q', verseContext: { reference: 'R', text: 't' } });
    sockets[0].onmessage({ data: JSON.stringify({ role: 'error', code: 'ask_ai_usage_unavailable', content: "Ask AI isn't available right now. Please try again in a moment." }) });
    const err = await p.catch(e => e);
    expect(err.kind).toBe('server');
    expect(verseAskErrorCopy(err)).toBe("Ask AI isn't available right now. Please try again in a moment.");
  });
});

describe('VerseAskOverlay at the limit', () => {
  const ANCHOR = { verse: { top: 300, bottom: 340 }, column: { left: 100, width: 600 } };
  function setup() {
    const onClose = vi.fn();
    render(
      <MemoryRouter>
        <UpgradeModal />
        <VerseAskOverlay userId="u1" reference="John 3:16" verseText="For God so loved" verseNum={16} anchor={ANCHOR} onClose={onClose} />
      </MemoryRouter>,
    );
    return { onClose, input: screen.getByLabelText('Question about John 3:16') };
  }
  const ask = async (input, text) => {
    fireEvent.change(input, { target: { value: text } });
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send question' })); });
  };

  test('keeps the question, hides Try again, opens the prompt with the local reset time', async () => {
    const { onClose, input } = setup();
    await ask(input, 'Who is speaking here?');
    await deliver(sockets[0], limitFrame());

    const alert = screen.getByRole('alert');
    expect(alert).toHaveTextContent(/You've used today's free Ask AI allowance\. It resets at 12:00\sAM\./);
    expect(alert.textContent).not.toMatch(/asked a lot/);
    expect(within(alert).queryByRole('button', { name: 'Try again' })).toBeNull();
    expect(input.value).toBe('Who is speaking here?');

    expect(getUpgradePrompt().info).toMatchObject({ resource: 'ask_ai', period: 'day' });
    const modal = await screen.findByTestId('upgrade-modal');
    expect(within(modal).getByText('Free Ask AI allowance used')).toBeInTheDocument();
    expect(modal).toHaveTextContent(/It resets at 12:00\sAM\. Subscribe for unlimited Ask AI\./);
    expect(onClose).not.toHaveBeenCalled();
  });

  test('outside taps and Escape do not close the overlay while the prompt is up', async () => {
    const { onClose, input } = setup();
    await ask(input, 'q');
    await deliver(sockets[0], limitFrame());
    expect(getUpgradePrompt()).not.toBeNull();
    fireEvent.pointerDown(document.body);
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(onClose).not.toHaveBeenCalled();
    expect(input.value).toBe('q');
    // Once the prompt is gone the overlay's own Escape works again.
    act(() => dismissUpgradePrompt());
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  test('regression: an ordinary server error still offers Try again and no prompt', async () => {
    const { input } = setup();
    await ask(input, 'q');
    await deliver(sockets[0], { role: 'error', content: 'Something went wrong.' });
    expect(screen.getByRole('button', { name: 'Try again' })).toBeInTheDocument();
    expect(getUpgradePrompt()).toBeNull();
  });

  test('a retry after the limit clears the limited state', async () => {
    const { input } = setup();
    await ask(input, 'q');
    await deliver(sockets[0], limitFrame());
    act(() => dismissUpgradePrompt());
    await ask(input, 'q again');
    await deliver(sockets[1], { role: 'assistant', content: 'The answer.' });
    expect(screen.getByText('The answer.')).toBeInTheDocument();
    expect(screen.queryByRole('alert')).toBeNull();
  });
});
