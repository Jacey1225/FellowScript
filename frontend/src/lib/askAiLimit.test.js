// Ask AI free allowance helpers (task 20261209-ask-ai-free-usage-limit, step 7).
// Frame parsing, local reset copy, the Account usage line and its hidden states.
// Run: cd frontend && npx vitest run src/lib/askAiLimit.test.js
import { describe, test, expect, beforeAll, afterAll } from 'vitest';
import {
  ASK_AI_GATE_CODES, ASK_AI_LIMIT_CODE, askAiLimitFromFrame, formatAskAiReset,
  askAiLimitMessage, askAiUsageLine,
} from './askAiLimit.js';

// Pin the browser timezone so "local time" is checkable. Node re-reads TZ on change.
const prevTz = process.env.TZ;
beforeAll(() => { process.env.TZ = 'America/Los_Angeles'; });
afterAll(() => { if (prevTz === undefined) delete process.env.TZ; else process.env.TZ = prevTz; });

// Server frame as api/backend/interactions/ask_ai_usage.limit_frame sends it.
// 08:00Z on Dec 10 is local midnight in Los Angeles (PST, UTC-8).
const LA_MIDNIGHT = '2026-12-10T08:00:00+00:00';
const limitFrame = (over = {}) => ({
  role: 'error', code: 'ask_ai_limit', agent_id: 'ask-ai', chat_id: 'c1',
  content: "You've used today's free Ask AI allowance. It resets at 12:00 AM. Subscribe for unlimited Ask AI.",
  resource: 'ask_ai', allowed: false, unlimited: false, used: 75000, limit: 75000, remaining: 0,
  resets_at: LA_MIDNIGHT, period: 'day', ...over,
});
// iOS and the old web verse ask map any of these to generic rate-limit copy.
const BANNED = /too many|slow down|rate/i;

describe('askAiLimitFromFrame', () => {
  test('maps an ask_ai_limit frame to upgrade-prompt info with a parsed reset date', () => {
    const info = askAiLimitFromFrame(limitFrame());
    expect(info).toMatchObject({ resource: 'ask_ai', paidOnly: false, used: 75000, limit: 75000, period: 'day' });
    expect(info.resetsAt).toBeInstanceOf(Date);
    expect(info.resetsAt.toISOString()).toBe('2026-12-10T08:00:00.000Z');
  });

  test('carries the monthly period', () => {
    expect(askAiLimitFromFrame(limitFrame({ period: 'month' })).period).toBe('month');
  });

  test('returns null for anything that is not an ask_ai_limit error', () => {
    expect(askAiLimitFromFrame(null)).toBeNull();
    expect(askAiLimitFromFrame({ role: 'assistant', content: 'hi' })).toBeNull();
    expect(askAiLimitFromFrame({ role: 'error', code: 'chat_limit' })).toBeNull();
    expect(askAiLimitFromFrame({ role: 'error', code: 'ask_ai_input_too_long', content: 'x' })).toBeNull();
    expect(askAiLimitFromFrame({ role: 'error', code: 'ask_ai_usage_unavailable', content: 'x' })).toBeNull();
    expect(askAiLimitFromFrame({ role: 'assistant', code: 'ask_ai_limit' })).toBeNull();
  });

  test('tolerates missing or junk numbers and dates (no fabricated values)', () => {
    const info = askAiLimitFromFrame({ role: 'error', code: 'ask_ai_limit', used: '5', limit: NaN, resets_at: 'not a date' });
    expect(info).toMatchObject({ used: null, limit: null, resetsAt: null, period: 'day', content: '' });
  });

  test('gate code list covers the three pre-flight codes', () => {
    expect(ASK_AI_GATE_CODES).toEqual(['ask_ai_limit', 'ask_ai_input_too_long', 'ask_ai_usage_unavailable']);
    expect(ASK_AI_LIMIT_CODE).toBe('ask_ai_limit');
  });
});

describe('local reset time', () => {
  test('daily reset renders in the browser zone', () => {
    expect(formatAskAiReset(LA_MIDNIGHT, 'day')).toMatch(/^12:00\sAM$/);
    // Same instant, server copy said UTC: the browser shows its own wall clock.
    expect(formatAskAiReset('2026-12-10T00:00:00Z', 'day')).toMatch(/^4:00\sPM$/);
  });

  test('monthly reset renders the date, plus the time when the account zone differs', () => {
    expect(formatAskAiReset('2027-01-01T08:00:00Z', 'month')).toBe('January 1');
    expect(formatAskAiReset('2027-01-01T00:00:00Z', 'month')).toMatch(/^December 31 at 4:00\sPM$/);
  });

  test('null when the server sent no time', () => {
    expect(formatAskAiReset(null)).toBeNull();
    expect(formatAskAiReset('garbage')).toBeNull();
  });

  test('limit copy uses the local time and avoids rate-limit words', () => {
    const day = askAiLimitMessage(askAiLimitFromFrame(limitFrame()));
    expect(day).toMatch(/^You've used today's free Ask AI allowance\. It resets at 12:00\sAM\.$/);
    const month = askAiLimitMessage(askAiLimitFromFrame(limitFrame({ period: 'month', resets_at: '2027-01-01T08:00:00Z' })));
    expect(month).toBe("You've used this month's free Ask AI allowance. It resets on January 1.");
    const noTime = askAiLimitMessage(askAiLimitFromFrame(limitFrame({ resets_at: null })));
    expect(noTime).toBe("You've used today's free Ask AI allowance.");
    for (const s of [day, month, noTime, askAiLimitMessage(null)]) expect(s).not.toMatch(BANNED);
  });
});

describe('askAiUsageLine (Account Plan Usage)', () => {
  const usage = (over = {}) => ({
    unlimited: false, enforced: true, period: 'day', used: 18750, limit: 75000, remaining: 56250,
    percent_used: 25, resets_at: LA_MIDNIGHT, ...over,
  });

  test('renders percent and local reset time, no raw tokens', () => {
    const line = askAiUsageLine(usage());
    expect(line.percent).toBe(25);
    expect(line.maxed).toBe(false);
    expect(line.text).toMatch(/^25% of today's Ask AI used, resets at 12:00\sAM$/);
    expect(line.text).not.toMatch(/18750|75000|token/i);
  });

  test('monthly period says this month and the date', () => {
    const line = askAiUsageLine(usage({ period: 'month', percent_used: 100, resets_at: '2027-01-01T08:00:00Z' }));
    expect(line.text).toBe("100% of this month's Ask AI used, resets on January 1");
    expect(line.maxed).toBe(true);
  });

  test('clamps and rounds the percent', () => {
    expect(askAiUsageLine(usage({ percent_used: 140 })).percent).toBe(100);
    expect(askAiUsageLine(usage({ percent_used: -3 })).percent).toBe(0);
    expect(askAiUsageLine(usage({ percent_used: 33.6 })).percent).toBe(34);
  });

  test('omits the reset clause when the server sent no time', () => {
    expect(askAiUsageLine(usage({ resets_at: null })).text).toBe("25% of today's Ask AI used");
  });

  test('hidden for subscribers, flag off, an older server, or a missing percent', () => {
    expect(askAiUsageLine(usage({ unlimited: true, percent_used: null, resets_at: null }))).toBeNull();
    // unlimited wins even if a percent were present.
    expect(askAiUsageLine(usage({ unlimited: true }))).toBeNull();
    expect(askAiUsageLine(usage({ enforced: false }))).toBeNull();
    expect(askAiUsageLine(undefined)).toBeNull();
    expect(askAiUsageLine(null)).toBeNull();
    expect(askAiUsageLine(usage({ percent_used: null }))).toBeNull();
    expect(askAiUsageLine('nope')).toBeNull();
  });

  test('an older server without `enforced` still shows the line', () => {
    const { enforced, ...rest } = usage();
    expect(askAiUsageLine(rest).percent).toBe(25);
  });
});
