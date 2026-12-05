// Task 20261204-voice-design-f. VoicePlayer's two presentations: the chat orb
// (tap to play, arrow-key seek, radial bars that fill, send-state line, waveform
// with seeded fallback) and the review ring (pointer scrub by angle on the
// annulus, drag with pointer capture, slider keyboard model).
//
// Run with: cd frontend && npm test -- --run src/components/VoicePlayer.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup, act } from '@testing-library/react';
import VoicePlayer from './VoicePlayer.jsx';
import { pauseAllPlayback } from '../lib/voicePlayback.js';
import { fallbackWaveform } from '../lib/voiceWave.js';
import { VOICE_COPY } from '../lib/voice.js';

beforeEach(() => {
  vi.spyOn(HTMLMediaElement.prototype, 'canPlayType').mockReturnValue('probably');
  vi.spyOn(HTMLMediaElement.prototype, 'play').mockImplementation(() => Promise.resolve());
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {});
  vi.spyOn(HTMLMediaElement.prototype, 'load').mockImplementation(() => {});
});
afterEach(() => { cleanup(); pauseAllPlayback(); vi.restoreAllMocks(); });

const audio = () => document.querySelector('audio');
const bars = (svg) => [...svg.querySelectorAll('line')];
const lens = (svg) => bars(svg).map((l) => [l.getAttribute('x1'), l.getAttribute('y1'), l.getAttribute('x2'), l.getAttribute('y2')].join());
const full = (n) => Array.from({ length: 48 }, (_, i) => (i === 0 ? 255 : n));

describe('orb (chat bubble)', () => {
  const orb = (props = {}) => render(<VoicePlayer src="https://s3/a" durationSeconds={42} messageId="m1" userId="u1" {...props} />);

  test('one button named for the duration, 48 aria-hidden bars, a hairline, duration line, no slider', () => {
    orb();
    const btn = screen.getByRole('button', { name: 'Play voice message, 42 seconds' });
    expect(btn).toHaveAttribute('aria-keyshortcuts', 'ArrowLeft ArrowRight');
    const svg = btn.querySelector('svg');
    expect(svg).toHaveAttribute('aria-hidden', 'true');
    expect(bars(svg)).toHaveLength(48);
    expect(svg.querySelector('circle.voice-ring-hairline')).not.toBeNull();
    expect(screen.getByText('0:42')).toBeInTheDocument();
    expect(screen.queryByRole('slider')).toBeNull();
    expect(document.querySelectorAll('.voice-bar-played')).toHaveLength(0);
  });
  test('arrow keys seek by 5 s, clamp at both ends, and ignore other keys', () => {
    orb();
    const btn = screen.getByRole('button', { name: /^Play voice message/ });
    fireEvent.keyDown(btn, { key: 'ArrowRight' });
    expect(screen.getByText('0:05 / 0:42')).toBeInTheDocument();
    expect(btn).toHaveAttribute('aria-description', '5 seconds of 42 seconds');
    fireEvent.keyDown(btn, { key: 'ArrowLeft' });
    fireEvent.keyDown(btn, { key: 'ArrowLeft' });
    expect(screen.getByText('0:42')).toBeInTheDocument(); // back at 0: the rest form
    for (let i = 0; i < 12; i += 1) fireEvent.keyDown(btn, { key: 'ArrowRight' });
    expect(screen.getByText('0:42 / 0:42')).toBeInTheDocument();
    expect(fireEvent.keyDown(btn, { key: 'a' })).toBe(true);
    expect(fireEvent.keyDown(btn, { key: 'ArrowRight' })).toBe(false); // handled, default prevented
  });
  test('the ring fills with the playhead: bars up to and including the current one turn gold', async () => {
    orb();
    fireEvent.click(screen.getByRole('button', { name: /^Play voice message/ }));
    await act(async () => { fireEvent.playing(audio()); });
    Object.defineProperty(audio(), 'currentTime', { configurable: true, writable: true, value: 21 });
    await act(async () => { fireEvent.timeUpdate(audio()); });
    expect(document.querySelectorAll('.voice-bar-played')).toHaveLength(25); // floor(21/42*48)+1
    expect(document.querySelectorAll('.voice-bar-unplayed')).toHaveLength(23);
    expect(screen.getByText('0:21 / 0:42')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Pause voice message' })).toBeInTheDocument();
  });
  test('the ring resets when playback ends', async () => {
    orb();
    fireEvent.click(screen.getByRole('button', { name: /^Play voice message/ }));
    await act(async () => { fireEvent.playing(audio()); });
    fireEvent.keyDown(screen.getByRole('button', { name: 'Pause voice message' }), { key: 'ArrowRight' });
    expect(document.querySelectorAll('.voice-bar-played').length).toBeGreaterThan(0);
    await act(async () => { fireEvent.ended(audio()); });
    expect(document.querySelectorAll('.voice-bar-played')).toHaveLength(0);
    expect(screen.getByText('0:42')).toBeInTheDocument();
  });
  test.each([
    ['sending', 'Sending', '0:42 · Sending'],
    ['failed', 'Not sent', '0:42 · Not sent'],
  ])('send state %s adds "%s" to the duration line', (state, word, text) => {
    orb({ sendState: state });
    expect(document.querySelector('.voice-orb-time')).toHaveTextContent(text);
    if (state === 'failed') expect(document.querySelector('.voice-orb-failed')).toHaveTextContent(word);
    else expect(document.querySelector('.voice-orb-failed')).toBeNull();
  });
  test('no send state: just the duration', () => {
    orb();
    expect(document.querySelector('.voice-orb-time').textContent).toBe('0:42');
  });
  test('unknown duration: --:--, still playable, arrow keys do nothing', () => {
    orb({ durationSeconds: null });
    const btn = screen.getByRole('button', { name: 'Play voice message' });
    expect(screen.getByText('--:--')).toBeInTheDocument();
    expect(fireEvent.keyDown(btn, { key: 'ArrowRight' })).toBe(true);
    expect(screen.getByText('--:--')).toBeInTheDocument();
    fireEvent.click(btn);
    expect(HTMLMediaElement.prototype.play).toHaveBeenCalled();
  });
  test('unsupported browser: dimmed ring, no button, no slider, explanatory line', () => {
    HTMLMediaElement.prototype.canPlayType.mockReturnValue('');
    orb();
    expect(screen.queryByRole('button')).toBeNull();
    expect(screen.queryByRole('slider')).toBeNull();
    expect(screen.getByText(VOICE_COPY.playUnsupported)).toBeInTheDocument();
    expect(document.querySelector('.voice-orb-btn')).toHaveStyle({ opacity: '0.4' });
  });
  test('removed: hairline outline, no bars, no button, italic "Voice message removed"', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => ({ ok: false, status: 404 })));
    orb({ src: null });
    fireEvent.click(screen.getByRole('button', { name: /^Play voice message/ }));
    await act(async () => {});
    expect(screen.getByText(VOICE_COPY.removed).tagName).toBe('EM');
    expect(screen.queryByRole('button')).toBeNull();
    expect(document.querySelectorAll('line')).toHaveLength(0);
    expect(document.querySelector('circle.voice-ring-hairline')).not.toBeNull();
    vi.unstubAllGlobals();
  });

  describe('waveform and the seeded fallback ring', () => {
    const ring = () => document.querySelector('.voice-orb-btn svg');
    test('a valid waveform sets the bar lengths (4..12 for 0..255)', () => {
      orb({ waveform: full(0) });
      const [first, second] = bars(ring());
      const length = (l) => Math.hypot(l.getAttribute('x2') - l.getAttribute('x1'), l.getAttribute('y2') - l.getAttribute('y1'));
      expect(length(first)).toBeCloseTo(12);
      expect(length(second)).toBeCloseTo(4);
    });
    test('missing waveform draws the deterministic seeded ring, identical on every render of the same id', () => {
      orb({ messageId: 'm1' });
      const a = lens(ring());
      cleanup();
      orb({ messageId: 'm1' });
      expect(lens(ring())).toEqual(a);
      cleanup();
      orb({ messageId: 'm2' });
      expect(lens(ring())).not.toEqual(a);
    });
    test.each([
      ['wrong length', [1, 2, 3]], ['out of range', full(300)], ['non-integers', full(1.5)],
      ['strings', full('9')], ['an object', { a: 1 }], ['null', null],
    ])('a bad waveform (%s) renders exactly like no waveform, never a broken state', (_, bad) => {
      orb({ messageId: 'm1', waveform: null });
      const expected = lens(ring());
      cleanup();
      orb({ messageId: 'm1', waveform: bad });
      expect(lens(ring())).toEqual(expected);
      expect(ring().innerHTML).not.toMatch(/NaN|undefined/);
    });
    test('the fallback is built from the seed (message id, then a local seed for pending sends)', () => {
      orb({ messageId: undefined, seed: 'c:1' });
      const withSeed = lens(ring());
      cleanup();
      orb({ messageId: 'whatever', seed: 'c:1' });
      expect(lens(ring())).toEqual(withSeed); // seed wins over the message id
      expect(fallbackWaveform('c:1')).toHaveLength(48);
    });
  });
});

describe('review ring', () => {
  const SIZE = 220; // the ring is 220px; its centre is (110, 110)
  const mountReview = (props = {}) => {
    const utils = render(<VoicePlayer variant="review" src="blob:take" durationSeconds={40} seed="review" {...props} />);
    const slider = screen.getByRole('slider', { name: 'Seek' });
    slider.getBoundingClientRect = () => ({ left: 0, top: 0, width: SIZE, height: SIZE, right: SIZE, bottom: SIZE });
    slider.setPointerCapture = vi.fn();
    return { ...utils, slider };
  };
  // jsdom has no PointerEvent; add the fields the handler reads.
  const ptr = (target, type, x, y, extra = {}) => {
    const ev = new Event(type, { bubbles: true, cancelable: true });
    Object.assign(ev, { clientX: x, clientY: y, pointerId: 1, pointerType: 'mouse', ...extra });
    act(() => { target.dispatchEvent(ev); });
  };
  // Point at `deg` clockwise from 12 o'clock, `r` px from the centre.
  const at = (deg, r) => {
    const a = (deg * Math.PI) / 180;
    return [110 + Math.sin(a) * r, 110 - Math.cos(a) * r];
  };

  test('slider exposes min, max, now and a spoken value; Play is a separate named button', () => {
    const { slider } = mountReview();
    expect(slider).toHaveAttribute('tabindex', '0');
    expect(slider).toHaveAttribute('aria-valuemin', '0');
    expect(slider).toHaveAttribute('aria-valuemax', '40');
    expect(slider).toHaveAttribute('aria-valuenow', '0');
    expect(slider).toHaveAttribute('aria-valuetext', '0 seconds of 40 seconds');
    expect(screen.getByRole('button', { name: 'Play voice message, 40 seconds' })).toBeInTheDocument();
    expect(screen.getByText('0:40')).toBeInTheDocument();
  });

  describe('pointer scrub', () => {
    test.each([
      ['3 o\'clock', 90, 10], ['6 o\'clock', 180, 20], ['9 o\'clock', 270, 30], ['between 3 and 6', 135, 15],
    ])('a press on the ring at %s seeks to %is', (_, deg, secs) => {
      const { slider } = mountReview();
      ptr(slider, 'pointerdown', ...at(deg, 80));
      expect(slider).toHaveAttribute('aria-valuenow', String(secs));
      expect(slider).toHaveAttribute('aria-valuetext', `${secs} second${secs === 1 ? '' : 's'} of 40 seconds`);
      expect(screen.getByText(`0:${String(secs).padStart(2, '0')} / 0:40`)).toBeInTheDocument();
      expect(slider.setPointerCapture).toHaveBeenCalledWith(1);
    });
    test('the annulus is radius 44..110: the centre button area and the outside do nothing', () => {
      const { slider } = mountReview();
      ptr(slider, 'pointerdown', ...at(90, 30));
      expect(slider).toHaveAttribute('aria-valuenow', '0');
      ptr(slider, 'pointerdown', ...at(90, 150));
      expect(slider).toHaveAttribute('aria-valuenow', '0');
      expect(slider.setPointerCapture).not.toHaveBeenCalled();
      ptr(slider, 'pointerdown', ...at(90, 44));
      expect(slider).toHaveAttribute('aria-valuenow', '10');
      ptr(slider, 'pointerup', ...at(90, 44));
      ptr(slider, 'pointerdown', ...at(180, 110));
      expect(slider).toHaveAttribute('aria-valuenow', '20');
    });
    test('dragging follows the finger at any radius, and stops on pointer up', () => {
      const { slider } = mountReview();
      ptr(slider, 'pointerdown', ...at(90, 80));
      ptr(slider, 'pointermove', ...at(180, 200)); // far outside the ring: still scrubs
      expect(slider).toHaveAttribute('aria-valuenow', '20');
      ptr(slider, 'pointermove', ...at(270, 60));
      expect(slider).toHaveAttribute('aria-valuenow', '30');
      ptr(slider, 'pointerup', ...at(270, 60));
      ptr(slider, 'pointermove', ...at(90, 80));
      expect(slider).toHaveAttribute('aria-valuenow', '30');
    });
    test('a move without a press does nothing; a cancelled pointer ends the drag', () => {
      const { slider } = mountReview();
      ptr(slider, 'pointermove', ...at(90, 80));
      expect(slider).toHaveAttribute('aria-valuenow', '0');
      ptr(slider, 'pointerdown', ...at(90, 80));
      ptr(slider, 'pointercancel', ...at(90, 80));
      ptr(slider, 'pointermove', ...at(180, 80));
      expect(slider).toHaveAttribute('aria-valuenow', '10');
    });
    test('works when the ring is drawn smaller than 220px (320px screens): coordinates are scaled', () => {
      const { slider } = mountReview();
      slider.getBoundingClientRect = () => ({ left: 10, top: 20, width: 110, height: 110, right: 120, bottom: 130 });
      // centre (65, 75); 3 o'clock at scaled radius 80 = 40px real.
      ptr(slider, 'pointerdown', 65 + 40, 75);
      expect(slider).toHaveAttribute('aria-valuenow', '10');
    });
    test('scrubbing seeks the audio element and keeps its playing state', async () => {
      const { slider } = mountReview();
      fireEvent.click(screen.getByRole('button', { name: /^Play voice message/ }));
      await act(async () => { fireEvent.playing(audio()); });
      Object.defineProperty(audio(), 'currentTime', { configurable: true, writable: true, value: 0 });
      ptr(slider, 'pointerdown', ...at(180, 80));
      expect(audio().currentTime).toBe(20);
      expect(screen.getByRole('button', { name: 'Pause voice message' })).toBeInTheDocument();
      expect(HTMLMediaElement.prototype.pause).not.toHaveBeenCalled();
    });
    test('with no known duration scrubbing does nothing', () => {
      const { slider } = mountReview({ durationSeconds: null });
      ptr(slider, 'pointerdown', ...at(90, 80));
      expect(slider).toHaveAttribute('aria-valuenow', '0');
      expect(slider).toHaveAttribute('aria-valuetext', 'Duration unknown');
    });
    test('an unmeasurable (zero-size) ring does nothing instead of dividing by zero', () => {
      const { slider } = mountReview();
      slider.getBoundingClientRect = () => ({ left: 0, top: 0, width: 0, height: 0 });
      ptr(slider, 'pointerdown', 100, 100);
      expect(slider).toHaveAttribute('aria-valuenow', '0');
    });
    test('the sweep: bars fill clockwise up to the scrub position', () => {
      const { slider } = mountReview();
      ptr(slider, 'pointerdown', ...at(90, 80));
      expect(document.querySelectorAll('.voice-review-slider .voice-bar-played')).toHaveLength(13); // floor(10/40*48)+1
    });
  });

  describe('keyboard', () => {
    const key = (slider, k) => fireEvent.keyDown(slider, { key: k });
    const now = (slider) => slider.getAttribute('aria-valuenow');
    test('Right/Up +5s, Left/Down -5s, clamped to 0..duration', () => {
      const { slider } = mountReview();
      key(slider, 'ArrowRight'); expect(now(slider)).toBe('5');
      key(slider, 'ArrowUp'); expect(now(slider)).toBe('10');
      key(slider, 'ArrowLeft'); expect(now(slider)).toBe('5');
      key(slider, 'ArrowDown'); expect(now(slider)).toBe('0');
      key(slider, 'ArrowLeft'); expect(now(slider)).toBe('0');
      for (let i = 0; i < 12; i += 1) key(slider, 'ArrowRight');
      expect(now(slider)).toBe('40');
      expect(slider).toHaveAttribute('aria-valuetext', '40 seconds of 40 seconds');
    });
    test('Home, End, PageUp and PageDown (10% = 4s here)', () => {
      const { slider } = mountReview();
      key(slider, 'End'); expect(now(slider)).toBe('40');
      key(slider, 'Home'); expect(now(slider)).toBe('0');
      key(slider, 'PageUp'); expect(now(slider)).toBe('4');
      key(slider, 'PageUp'); expect(now(slider)).toBe('8');
      key(slider, 'PageDown'); expect(now(slider)).toBe('4');
    });
    test('handled keys are default-prevented; others are left alone', () => {
      const { slider } = mountReview();
      expect(fireEvent.keyDown(slider, { key: 'ArrowRight' })).toBe(false);
      expect(fireEvent.keyDown(slider, { key: 'Home' })).toBe(false);
      expect(fireEvent.keyDown(slider, { key: 'Tab' })).toBe(true);
      expect(fireEvent.keyDown(slider, { key: ' ' })).toBe(true);
    });
    test('with no known duration the keys do nothing', () => {
      const { slider } = mountReview({ durationSeconds: null });
      key(slider, 'ArrowRight'); key(slider, 'End');
      expect(now(slider)).toBe('0');
    });
    test('Play stays a separate control: Space/Enter on the slider do not toggle playback', () => {
      const { slider } = mountReview();
      key(slider, ' '); key(slider, 'Enter');
      expect(HTMLMediaElement.prototype.play).not.toHaveBeenCalled();
    });
  });

  test('review plays the take it was given; Play toggles and one player at a time still holds', async () => {
    const { slider } = mountReview();
    fireEvent.click(screen.getByRole('button', { name: 'Play voice message, 40 seconds' }));
    await act(async () => { fireEvent.playing(audio()); });
    expect(screen.getByRole('button', { name: 'Pause voice message' })).toBeInTheDocument();
    act(() => pauseAllPlayback());
    expect(screen.getByRole('button', { name: 'Play voice message, 40 seconds' })).toBeInTheDocument();
    expect(slider).toBeInTheDocument();
  });
});
