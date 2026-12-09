// Account "Plan Usage" Ask AI row (task 20261209-ask-ai-free-usage-limit, step 7).
// Reads GET /subscriptions/user/{id}/usage `ask_ai`: percent + local reset time,
// a progress bar, no raw tokens; hidden for subscribers, with the flag off, and
// for an older server that sends no `ask_ai` key. Existing meters stay.
// Run: cd frontend && npx vitest run src/pages/Account.askAiUsage.test.jsx
import React from 'react';
import { describe, test, expect, vi, afterEach, beforeAll, afterAll } from 'vitest';
import { render, screen, cleanup, within } from '@testing-library/react';
import { MemoryRouter, Routes, Route } from 'react-router-dom';
import Account from './Account.jsx';

vi.mock('../components/AppNav.jsx', () => ({ default: () => <div data-testid="app-nav" /> }));
vi.mock('../components/AppBloom.jsx', () => ({ default: () => null }));
vi.mock('../components/DonationButton.jsx', () => ({ default: () => null }));

const mockUseAuth = vi.fn();
vi.mock('../context/AuthContext.jsx', () => ({ useAuth: () => mockUseAuth() }));

const prevTz = process.env.TZ;
beforeAll(() => { process.env.TZ = 'America/Los_Angeles'; });
afterAll(() => { if (prevTz === undefined) delete process.env.TZ; else process.env.TZ = prevTz; });

const USER = { user_id: 'user-1', username: 'tester', email: 't@example.com' };
const jr = (body, ok = true, status = ok ? 200 : 500) => ({ ok, status, json: async () => body });
const RESOURCES = { notes: { used: 3, limit: 10 }, agent_events: { used: 1, limit: 5 }, agent_notifications: { used: 0, limit: 5 } };
// Shape from api/backend/interactions/ask_ai_usage.usage_view.
const ASK_AI = {
  unlimited: false, enforced: true, period: 'day', used: 18750, limit: 75000, remaining: 56250,
  percent_used: 25, resets_at: '2026-12-10T08:00:00+00:00',
  daily_used: 18750, daily_limit: 75000, monthly_used: 18750, monthly_limit: 600000,
};

function makeFetch(usage) {
  return vi.fn(async (url) => {
    const u = String(url);
    if (/\/notes\/highlight\/user-1$/.test(u)) return jr({});
    if (/\/notes\/user-1$/.test(u)) return jr({});
    if (/\/agent\/user-1$/.test(u)) return jr({});
    if (/\/subscriptions\/user\/user-1\/usage$/.test(u)) return jr(usage);
    if (/\/subscriptions\/user\/user-1\/requests$/.test(u)) return jr([]);
    if (/\/subscriptions\/user\/user-1$/.test(u)) return jr({}, false, 404);
    if (/\/friends\/user-1$/.test(u)) return jr([]);
    if (/\/user\/user-1$/.test(u)) return jr({ ...USER, friends: [], groups: [], friend_requests: [] });
    if (/\/blocks\/user-1$/.test(u)) return jr([]);
    return jr({}, false, 404);
  });
}
async function renderWith(usage) {
  global.fetch = makeFetch(usage);
  mockUseAuth.mockReturnValue({ user: USER, signOut: vi.fn(), updateUser: vi.fn() });
  render(
    <MemoryRouter initialEntries={['/account']}>
      <Routes><Route path="/account" element={<Account />} /></Routes>
    </MemoryRouter>,
  );
  const card = (await screen.findByText('Plan Usage')).closest('.ant-card');
  return within(card);
}

afterEach(() => { cleanup(); vi.restoreAllMocks(); });

describe('Account Ask AI usage row', () => {
  test('free user sees percent and the local reset time, with a progress bar', async () => {
    const planUsage = await renderWith({ subscribed: false, window_days: 7, resources: RESOURCES, ask_ai: ASK_AI });
    const row = screen.getByTestId('ask-ai-usage');
    expect(within(row).getByText('Ask AI')).toBeInTheDocument();
    expect(row).toHaveTextContent(/25% of today's Ask AI used, resets at 12:00\sAM/);
    expect(row.textContent).not.toMatch(/18750|75000|600000|token/i);
    const bar = row.querySelector('.ant-progress');
    expect(bar).not.toBeNull();
    expect(row.querySelector('[aria-label*="25% of today\'s Ask AI used"]')).not.toBeNull();
    // Existing meters are still there.
    expect(planUsage.getByText('Notes')).toBeInTheDocument();
    expect(planUsage.getByText('Notifications')).toBeInTheDocument();
  });

  test('monthly ceiling says this month and the date', async () => {
    await renderWith({ subscribed: false, window_days: 7, resources: RESOURCES,
      ask_ai: { ...ASK_AI, period: 'month', percent_used: 100, resets_at: '2027-01-01T08:00:00+00:00' } });
    expect(screen.getByTestId('ask-ai-usage')).toHaveTextContent("100% of this month's Ask AI used, resets on January 1");
  });

  test.each([
    ['subscriber (unlimited)', { ...ASK_AI, unlimited: true, percent_used: null, resets_at: null, remaining: null }],
    ['flag off for this user', { ...ASK_AI, enforced: false }],
    ['older server with no ask_ai key', undefined],
  ])('hidden for %s, other meters unchanged', async (_label, askAi) => {
    const usage = { subscribed: false, window_days: 7, resources: RESOURCES };
    if (askAi !== undefined) usage.ask_ai = askAi;
    const planUsage = await renderWith(usage);
    expect(screen.queryByTestId('ask-ai-usage')).toBeNull();
    expect(planUsage.getByText('Notes')).toBeInTheDocument();
    expect(planUsage.getByText('Notifications')).toBeInTheDocument();
  });
});
