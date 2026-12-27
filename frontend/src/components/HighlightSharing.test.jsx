// "Share my highlights" on web: the Account switch and the one-time prompt
// (task 20261227-joined-highlights-fellowship). Only server-confirmed values show.

import React from 'react';
import { render, screen, fireEvent, waitFor, cleanup } from '@testing-library/react';
import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';

const mockAuth = { user: { user_id: 'u1' } };
vi.mock('../context/AuthContext.jsx', () => ({ useAuth: () => mockAuth }));

import HighlightSharingPrompt, {
  HighlightSharingSwitch, SHARING_ON_CAPTION, SHARING_OFF_CAPTION,
} from './HighlightSharing.jsx';

const reply = (status, body = {}) => ({ ok: status < 400, status, json: async () => body });
let calls;

// get/put are [status, body]
function server(get, put = [200, {}]) {
  calls = [];
  global.fetch = vi.fn(async (url, opts = {}) => {
    calls.push({ url: String(url), method: opts.method || 'GET', body: opts.body && JSON.parse(opts.body) });
    return reply(...(opts.method === 'PUT' ? put : get));
  });
}

beforeEach(() => {
  window.matchMedia = window.matchMedia || (() => ({
    matches: false, addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {},
  }));
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); });

const theSwitch = () => screen.getByRole('switch', { name: 'Share my highlights' });

describe('HighlightSharingSwitch', () => {
  it('shows the server value and saves a change', async () => {
    server([200, { share_highlights: false, asked: true }]);
    render(<HighlightSharingSwitch userId="u1" />);
    await screen.findByText(SHARING_OFF_CAPTION);
    fireEvent.click(theSwitch());
    await screen.findByText(SHARING_ON_CAPTION);
    const put = calls.find(c => c.method === 'PUT');
    expect(put.url).toContain('/notes/highlight-sharing/u1');
    expect(put.body).toEqual({ share_highlights: true });
  });

  it('keeps the old value and says so when the save fails', async () => {
    server([200, { share_highlights: false, asked: true }], [500, {}]);
    render(<HighlightSharingSwitch userId="u1" />);
    await screen.findByText(SHARING_OFF_CAPTION);
    fireEvent.click(theSwitch());
    await screen.findByText(/Couldn.t save/);
    expect(theSwitch().getAttribute('aria-checked')).toBe('false');
  });

  it('is disabled when the setting cannot be loaded', async () => {
    server([500, {}]);
    render(<HighlightSharingSwitch userId="u1" />);
    await screen.findByText(/Couldn.t load/);
    expect(theSwitch().disabled).toBe(true);
  });

  it('is hidden on a server without the setting', async () => {
    server([404, {}]);
    const { container } = render(<HighlightSharingSwitch userId="u1" />);
    await waitFor(() => expect(container.innerHTML).toBe(''));
  });
});

describe('HighlightSharingPrompt', () => {
  const title = 'Share your highlights with friends?';

  it.each([
    ['Keep private', false],
    ['Share my highlights', true],
  ])('asks an unanswered account; "%s" records %s', async (label, value) => {
    server([200, { share_highlights: false, asked: false }]);
    render(<><HighlightSharingPrompt /><HighlightSharingSwitch userId="u1" /></>);
    await screen.findByText(title);
    fireEvent.click(screen.getByRole('button', { name: label }));
    await waitFor(() => expect(calls.find(c => c.method === 'PUT')?.body).toEqual({ share_highlights: value }));
    // the Account switch follows the answer
    await screen.findByText(value ? SHARING_ON_CAPTION : SHARING_OFF_CAPTION, { selector: 'span' });
  });

  it('never asks an account that already answered', async () => {
    server([200, { share_highlights: true, asked: true }]);
    render(<HighlightSharingPrompt />);
    await waitFor(() => expect(calls).toHaveLength(1));
    expect(screen.queryByText(title)).toBeNull();
  });

  it('offers "Not now" only after a failed save', async () => {
    server([200, { share_highlights: false, asked: false }], [500, {}]);
    render(<HighlightSharingPrompt />);
    await screen.findByText(title);
    expect(screen.queryByRole('button', { name: 'Not now' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Keep private' }));
    expect(await screen.findByRole('button', { name: 'Not now' })).toBeTruthy();
  });
});
