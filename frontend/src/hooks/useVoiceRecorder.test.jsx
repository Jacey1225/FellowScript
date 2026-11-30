// Task 20261128-chat-voice-messages: useVoiceRecorder while the microphone
// permission request is still pending -- playback started meanwhile is paused
// before capture, and hiding or leaving the page abandons the request.
//
// Run with: cd frontend && npm test -- --run src/hooks/useVoiceRecorder.test.jsx
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderHook, act } from '@testing-library/react';
import { useVoiceRecorder } from './useVoiceRecorder.js';
import { claimPlayback, pauseAllPlayback } from '../lib/voicePlayback.js';

let recorders;
let grant;
let deny;
let track;

class FakeRecorder {
  static isTypeSupported() { return true; }
  constructor() { this.state = 'inactive'; this.mimeType = 'audio/mp4;codecs=mp4a.40.2'; recorders.push(this); }
  start() { this.state = 'recording'; this.onStart?.(); }
  stop() { this.state = 'inactive'; }
}

const setVisibility = (value) => {
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => value });
};

beforeEach(() => {
  recorders = [];
  track = { stop: vi.fn(), onended: null };
  window.MediaRecorder = FakeRecorder;
  Object.defineProperty(navigator, 'mediaDevices', {
    configurable: true,
    value: { getUserMedia: vi.fn(() => new Promise((res, rej) => { grant = () => res({ getTracks: () => [track] }); deny = rej; })) },
  });
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => {
  pauseAllPlayback();
  delete window.MediaRecorder;
  delete navigator.mediaDevices;
  delete document.visibilityState;
  vi.restoreAllMocks();
});

function pending() {
  const hook = renderHook(() => useVoiceRecorder({ resetKey: 'c1' }));
  act(() => { hook.result.current.start(); });
  expect(hook.result.current.phase).toBe('requesting');
  return hook;
}

describe('pending permission request', () => {
  test('playback started while pending is paused when recording begins', async () => {
    const { result, unmount } = pending();
    const player = { pause: vi.fn() };
    act(() => { claimPlayback(player); });
    expect(player.pause).not.toHaveBeenCalled();
    await act(async () => { grant(); });
    expect(player.pause).toHaveBeenCalled();
    expect(result.current.phase).toBe('recording');
    unmount();
  });

  test('hiding the tab abandons the request: a later grant releases the mic and records nothing', async () => {
    const { result } = pending();
    setVisibility('hidden');
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    expect(result.current.phase).toBe('idle');
    setVisibility('visible');
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    await act(async () => { grant(); });
    expect(track.stop).toHaveBeenCalled();
    expect(recorders).toHaveLength(0);
    expect(result.current.phase).toBe('idle');
  });

  test('pagehide abandons the request too, and a late denial shows no notice', async () => {
    const { result } = pending();
    act(() => { window.dispatchEvent(new Event('pagehide')); });
    await act(async () => { deny(Object.assign(new Error('no'), { name: 'NotAllowedError' })); });
    expect(result.current.phase).toBe('idle');
    expect(result.current.notice).toBe('');
  });

  test('a visibility change that leaves the page visible keeps the request', async () => {
    const { result, unmount } = pending();
    setVisibility('visible');
    act(() => { document.dispatchEvent(new Event('visibilitychange')); });
    await act(async () => { grant(); });
    expect(result.current.phase).toBe('recording');
    unmount();
    expect(track.stop).toHaveBeenCalled();
  });
});
