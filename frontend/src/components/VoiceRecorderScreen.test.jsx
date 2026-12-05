// Task 20261204-voice-design-f. The full-panel recorder / review screen,
// rendered against a fabricated recorder so each state is exact: layout and
// labels, the 30-seconds-left state, focus start and trap, Escape, X, swipe
// down, ring swell, and the review actions.
//
// Run with: cd frontend && npm test -- --run src/components/VoiceRecorderScreen.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup, act, within } from '@testing-library/react';
import VoiceRecorderScreen from './VoiceRecorderScreen.jsx';
import { VOICE_COPY } from '../lib/voice.js';

const TAKE = { url: 'blob:take', durationMs: 42000, waveform: null };

function makeRecorder(over = {}) {
  return {
    phase: 'recording', elapsedMs: 7000, take: null, note: '', error: null,
    levelRef: { current: 0 }, stop: vi.fn(), discard: vi.fn(), send: vi.fn(), ...over,
  };
}
const mount = (over) => {
  const recorder = makeRecorder(over);
  const utils = render(<VoiceRecorderScreen recorder={recorder} />);
  return { recorder, ...utils, again: (next) => utils.rerender(<VoiceRecorderScreen recorder={{ ...recorder, ...next }} />) };
};
const review = (over = {}) => ({ phase: 'preview', take: TAKE, ...over });
const dialog = () => screen.getByRole('dialog', { name: 'Voice message recorder' });
const discardAction = () => document.querySelector('.voice-screen .voice-btn-outline');

beforeEach(() => {
  vi.spyOn(HTMLMediaElement.prototype, 'canPlayType').mockReturnValue('probably');
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {});
  vi.spyOn(HTMLMediaElement.prototype, 'load').mockImplementation(() => {});
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); });

describe('recording', () => {
  test('is a modal dialog with the prompt, timer, hint, three aria-hidden rings and Stop focused', () => {
    mount();
    const d = dialog();
    expect(d).toHaveAttribute('aria-modal', 'true');
    expect(within(d).getByText("Say what's on your heart")).toBeInTheDocument();
    expect(d).toHaveTextContent('0:07');
    expect(within(d).getByText('Swipe down to discard')).toBeInTheDocument();
    const rings = d.querySelector('.voice-rings');
    expect(rings).toHaveAttribute('aria-hidden', 'true');
    expect(rings.querySelectorAll('.voice-ring')).toHaveLength(3);
    expect(d.querySelector('.voice-rec-dot')).toHaveAttribute('aria-hidden', 'true');
    expect(screen.getByRole('button', { name: 'Stop recording' })).toHaveFocus();
  });
  test('X is "Close recorder" and discards; Stop stops', () => {
    const { recorder } = mount();
    fireEvent.click(screen.getByRole('button', { name: 'Close recorder' }));
    expect(recorder.discard).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Stop recording' }));
    expect(recorder.stop).toHaveBeenCalledTimes(1);
    expect(recorder.send).not.toHaveBeenCalled();
  });
  test('before the last 30 seconds there is no "left" line and the timer is not in the warning state', () => {
    mount({ elapsedMs: 269000 });
    expect(screen.queryByText(/left$/)).toBeNull();
    expect(document.querySelector('.voice-screen-timer-warning')).toBeNull();
  });
  test('the last 30 seconds turn the timer gold and add "0:29 left"', () => {
    mount({ elapsedMs: 271000 });
    expect(document.querySelector('.voice-screen-timer-warning')).toHaveTextContent('4:31');
    expect(screen.getByText('0:29 left')).toBeInTheDocument();
  });
  test('requesting: spinner instead of Stop, waiting text, X still works, no timer', () => {
    const { recorder } = mount({ phase: 'requesting', elapsedMs: 0 });
    expect(screen.queryByRole('button', { name: 'Stop recording' })).toBeNull();
    expect(screen.getByRole('img', { name: 'Waiting for microphone access' })).toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('Waiting for microphone access');
    expect(document.querySelector('.voice-screen-timer')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Close recorder' }));
    expect(recorder.discard).toHaveBeenCalled();
  });
  test('does not show review controls while recording', () => {
    mount();
    expect(screen.queryByRole('slider')).toBeNull();
    expect(screen.queryByRole('button', { name: /Send voice message/ })).toBeNull();
    expect(discardAction()).toBeNull();
  });
});

describe('Escape and focus trap', () => {
  test('Escape while recording stops to review and never discards', () => {
    const { recorder } = mount();
    fireEvent.keyDown(screen.getByRole('button', { name: 'Stop recording' }), { key: 'Escape' });
    expect(recorder.stop).toHaveBeenCalledTimes(1);
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('Escape while waiting for the microphone abandons the request', () => {
    const { recorder } = mount({ phase: 'requesting' });
    fireEvent.keyDown(dialog(), { key: 'Escape' });
    expect(recorder.discard).toHaveBeenCalledTimes(1);
  });
  test('Escape in review discards', () => {
    const { recorder } = mount(review());
    fireEvent.keyDown(dialog(), { key: 'Escape' });
    expect(recorder.discard).toHaveBeenCalledTimes(1);
  });
  test.each([['sending'], ])('Escape is ignored while a send is in flight (%s)', () => {
    const { recorder } = mount(review({ phase: 'sending' }));
    fireEvent.keyDown(dialog(), { key: 'Escape' });
    expect(recorder.discard).not.toHaveBeenCalled();
    expect(recorder.stop).not.toHaveBeenCalled();
  });
  test('Escape is stopped from reaching handlers behind the dialog', () => {
    const outer = vi.fn();
    mount();
    document.addEventListener('keydown', outer);
    fireEvent.keyDown(screen.getByRole('button', { name: 'Stop recording' }), { key: 'Escape' });
    document.removeEventListener('keydown', outer);
    // React's synthetic stopPropagation halts the native bubble at the root container.
    expect(outer).not.toHaveBeenCalled();
  });
  test('recording: Tab from the last control wraps to X and Shift+Tab from X wraps to Stop', () => {
    mount();
    const x = screen.getByRole('button', { name: 'Close recorder' });
    const stop = screen.getByRole('button', { name: 'Stop recording' });
    stop.focus();
    expect(fireEvent.keyDown(stop, { key: 'Tab' })).toBe(false); // default prevented
    expect(x).toHaveFocus();
    expect(fireEvent.keyDown(x, { key: 'Tab', shiftKey: true })).toBe(false);
    expect(stop).toHaveFocus();
  });
  test('recording: Tab in the middle is left to the browser', () => {
    mount();
    const x = screen.getByRole('button', { name: 'Close recorder' });
    x.focus();
    expect(fireEvent.keyDown(x, { key: 'Tab' })).toBe(true);
  });
  test('review: order is X, ring slider, Play, Discard, Send; the trap wraps Send to X and X back to Send', () => {
    mount(review());
    const x = screen.getAllByRole('button', { name: 'Discard recording' })[0];
    const send = screen.getByRole('button', { name: 'Send voice message' });
    const order = [...dialog().querySelectorAll('button:not([disabled]), [tabindex="0"]')];
    const names = order.map((n) => n.getAttribute('aria-label'));
    expect(names).toEqual(['Discard recording', 'Seek', 'Play voice message, 42 seconds', 'Discard recording', 'Send voice message']);
    send.focus();
    expect(fireEvent.keyDown(send, { key: 'Tab' })).toBe(false);
    expect(x).toHaveFocus();
    expect(fireEvent.keyDown(x, { key: 'Tab', shiftKey: true })).toBe(false);
    expect(send).toHaveFocus();
  });
  test('the trap ignores disabled buttons while sending', () => {
    mount(review({ phase: 'sending' }));
    const ring = screen.getByRole('slider', { name: 'Seek' });
    const play = screen.getByRole('button', { name: 'Play voice message, 42 seconds' });
    // X, Discard and Send are all disabled, so Play is the last tab stop and wraps to the ring.
    play.focus();
    expect(fireEvent.keyDown(play, { key: 'Tab' })).toBe(false);
    expect(ring).toHaveFocus();
  });
  test('focus moves to Play (never Send) when the screen enters review', () => {
    const m = mount();
    expect(screen.getByRole('button', { name: 'Stop recording' })).toHaveFocus();
    m.again(review());
    expect(screen.getByRole('button', { name: 'Play voice message, 42 seconds' })).toHaveFocus();
    expect(screen.getByRole('button', { name: 'Send voice message' })).not.toHaveFocus();
  });
});

describe('review', () => {
  test('Discard (outline) and Send (gold); X is also "Discard recording"; no prompt line', () => {
    const { recorder } = mount(review());
    expect(screen.queryByText("Say what's on your heart")).toBeNull();
    expect(screen.queryByText('Swipe down to discard')).toBeNull();
    expect(screen.getAllByRole('button', { name: 'Discard recording' })).toHaveLength(2);
    fireEvent.click(discardAction());
    expect(recorder.discard).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole('button', { name: 'Send voice message' }));
    expect(recorder.send).toHaveBeenCalledTimes(1);
    expect(screen.getByText('0:42')).toBeInTheDocument();
  });
  test('Send is flat gold: the stylesheet gives no gradient, shadow or glow to the voice controls', async () => {
    const fs = await import('fs');
    const css = fs.readFileSync(`${process.cwd()}/src/styles/global.css`, 'utf8');
    const stripped = css.replace(/\/\*[\s\S]*?\*\//g, '');
    const voiceRules = stripped.split('}').filter((r) => /\.voice-/.test(r.split('{')[0]));
    expect(voiceRules.length).toBeGreaterThan(10);
    for (const rule of voiceRules) {
      expect(rule).not.toMatch(/-gradient\(|box-shadow:\s*(?!none)|text-shadow:\s*(?!none)|drop-shadow\(|blur\(/);
    }
  });
  test('short landscape: the review ring shrinks and the body scrolls so notes stay above Discard/Send', async () => {
    const fs = await import('fs');
    const css = fs.readFileSync(`${process.cwd()}/src/styles/global.css`, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
    const block = (query) => {
      const start = css.indexOf(`@media (${query})`);
      expect(start).toBeGreaterThan(-1);
      return css.slice(start, css.indexOf('\n}\n', start));
    };
    const short = block('max-height: 480px');
    expect(short).toMatch(/\.voice-screen-body\s*\{[^}]*overflow-y:\s*auto/);
    expect(short).toMatch(/\.voice-review-ring\s*\{[^}]*width:\s*140px/);
    expect(block('max-height: 340px')).toMatch(/\.voice-review-ring\s*\{[^}]*width:\s*108px/);
  });
  test('a limit / interruption note and the error are announced (status / alert)', () => {
    mount(review({ note: VOICE_COPY.reachedLimit, error: 'errorNetwork' }));
    expect(screen.getByText(VOICE_COPY.reachedLimit).closest('[role="status"]')).not.toBeNull();
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.errorNetwork);
  });
  test('sending: X, Discard and Send are disabled and read "Sending"; the ring and Play stay usable', () => {
    mount(review({ phase: 'sending' }));
    screen.getAllByRole('button', { name: 'Discard recording' }).forEach((b) => expect(b).toBeDisabled());
    const send = screen.getByRole('button', { name: 'Send voice message' });
    expect(send).toBeDisabled();
    expect(send).toHaveTextContent('Sending');
    expect(screen.getAllByText('Sending').length).toBeGreaterThan(0);
    expect(screen.getByRole('button', { name: 'Play voice message, 42 seconds' })).not.toBeDisabled();
    expect(screen.getByRole('slider', { name: 'Seek' })).toBeInTheDocument();
  });
  test('send failed: Send becomes Retry, the error shows, Discard and X are enabled', () => {
    const { recorder } = mount(review({ phase: 'failed', error: 'errorRate' }));
    const retry = screen.getByRole('button', { name: 'Retry sending voice message' });
    expect(retry).toHaveTextContent('Retry');
    expect(screen.queryByRole('button', { name: 'Send voice message' })).toBeNull();
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.errorRate);
    screen.getAllByRole('button', { name: 'Discard recording' }).forEach((b) => expect(b).not.toBeDisabled());
    fireEvent.click(retry);
    expect(recorder.send).toHaveBeenCalledTimes(1);
  });
  test('too large: error, Discard only, no Send or Retry', () => {
    mount(review({ phase: 'failed', error: 'errorTooLarge' }));
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.errorTooLarge);
    expect(screen.queryByRole('button', { name: /Send voice message|Retry sending/ })).toBeNull();
    expect(discardAction()).toBeInTheDocument();
  });
});

describe('swipe down to discard (touch only)', () => {
  // jsdom has no PointerEvent, so the coordinates are put on the event by hand.
  const pointer = (type, target, props) => {
    const ev = new Event(type, { bubbles: true, cancelable: true });
    Object.assign(ev, { pointerType: 'touch', clientX: 100, ...props });
    act(() => { target.dispatchEvent(ev); });
  };
  const drag = (target, dy, over = {}) => {
    pointer('pointerdown', target, { clientY: 100, ...over });
    pointer('pointermove', target, { clientY: 100 + dy, ...over });
    pointer('pointerup', target, { clientY: 100 + dy, ...over });
  };
  afterEach(() => vi.useRealTimers());

  test('a 150px drag on the background discards', () => {
    const { recorder } = mount();
    drag(document.querySelector('.voice-screen-prompt'), 150);
    expect(recorder.discard).toHaveBeenCalledTimes(1);
  });
  test('a short slow drag springs back and does not discard', () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    const { recorder } = mount();
    const target = document.querySelector('.voice-screen-prompt');
    pointer('pointerdown', target, { clientY: 100 });
    vi.setSystemTime(Date.now() + 2000);
    pointer('pointermove', target, { clientY: 160 });
    const body = document.querySelector('.voice-screen-body');
    expect(body.style.transform).toBe('translateY(60px)');
    pointer('pointerup', target, { clientY: 160 });
    expect(recorder.discard).not.toHaveBeenCalled();
    expect(body.style.transform).toBe('');
  });
  test('a fast flick over 24px discards even below the 120px distance', () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    const { recorder } = mount();
    const target = document.querySelector('.voice-screen-prompt');
    pointer('pointerdown', target, { clientY: 100 });
    vi.setSystemTime(Date.now() + 40); // 60px in 40ms = 1.5 px/ms
    pointer('pointermove', target, { clientY: 160 });
    pointer('pointerup', target, { clientY: 160 });
    expect(recorder.discard).toHaveBeenCalledTimes(1);
  });
  test('a tiny movement never discards', () => {
    const { recorder } = mount();
    drag(document.querySelector('.voice-screen-prompt'), 10);
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('upward drags are ignored', () => {
    const { recorder } = mount();
    drag(document.querySelector('.voice-screen-prompt'), -200);
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('a mouse drag never discards', () => {
    const { recorder } = mount();
    drag(document.querySelector('.voice-screen-prompt'), 300, { pointerType: 'mouse' });
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('a drag that starts on the Stop button does not discard', () => {
    const { recorder } = mount();
    drag(screen.getByRole('button', { name: 'Stop recording' }), 300);
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('the review screen does not swipe-discard (a stray scrub must not lose the take)', () => {
    const { recorder } = mount(review());
    drag(document.querySelector('.voice-screen-body'), 300);
    expect(recorder.discard).not.toHaveBeenCalled();
  });
  test('a cancelled pointer ends the drag without discarding', () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    const { recorder } = mount();
    const target = document.querySelector('.voice-screen-prompt');
    pointer('pointerdown', target, { clientY: 100 });
    vi.setSystemTime(Date.now() + 2000);
    pointer('pointermove', target, { clientY: 130 });
    pointer('pointercancel', target, { clientY: 130 });
    pointer('pointerup', target, { clientY: 400 });
    expect(recorder.discard).not.toHaveBeenCalled();
  });
});

describe('ring swell', () => {
  let rafCallbacks;
  beforeEach(() => {
    rafCallbacks = [];
    vi.stubGlobal('requestAnimationFrame', (cb) => { rafCallbacks.push(cb); return rafCallbacks.length; });
    vi.stubGlobal('cancelAnimationFrame', vi.fn());
    window.matchMedia = undefined;
  });
  afterEach(() => { vi.unstubAllGlobals(); delete window.matchMedia; });
  const frame = () => act(() => { const cbs = rafCallbacks; rafCallbacks = []; cbs.forEach((cb) => cb(0)); });
  const rings = () => [...document.querySelectorAll('.voice-ring')];

  test('outer rings swell less than inner ones, and idle is flagged under 0.05', () => {
    const { recorder } = mount();
    frame();
    expect(document.querySelector('.voice-rings')).toHaveAttribute('data-idle', 'true');
    expect(rings().map((r) => r.style.transform)).toEqual(['scale(1)', 'scale(1)', 'scale(1)']);
    recorder.levelRef.current = 1;
    frame();
    expect(document.querySelector('.voice-rings')).toHaveAttribute('data-idle', 'false');
    expect(rings().map((r) => r.style.transform)).toEqual(['scale(1.1)', 'scale(1.07)', 'scale(1.04)']);
    expect(Number(rings()[0].style.opacity)).toBeCloseTo(0.28);
    expect(Number(rings()[2].style.opacity)).toBeCloseTo(0.2);
  });
  test('out-of-range levels are clamped to 0..1', () => {
    const { recorder } = mount();
    recorder.levelRef.current = 7;
    frame();
    expect(rings()[0].style.transform).toBe('scale(1.1)');
    recorder.levelRef.current = -3;
    frame();
    expect(rings()[0].style.transform).toBe('scale(1)');
  });
  test('rings stay static while waiting for the microphone', () => {
    mount({ phase: 'requesting' });
    expect(rafCallbacks).toHaveLength(0);
  });
  test('reduced motion: no frame loop at all', () => {
    window.matchMedia = vi.fn(() => ({ matches: true }));
    mount();
    expect(rafCallbacks).toHaveLength(0);
    expect(rings()).toHaveLength(3);
  });
  test('the frame loop is cancelled on unmount', () => {
    const m = mount();
    m.unmount();
    expect(cancelAnimationFrame).toHaveBeenCalled();
  });
  test('a missing level source leaves the rings idle without throwing', () => {
    mount({ levelRef: undefined });
    expect(() => frame()).not.toThrow();
    expect(rings()[0].style.transform).toBe('scale(1)');
  });
});
