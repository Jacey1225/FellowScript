// Task 20261204-voice-design-f. Design F "Stillness": the full-panel recorder
// and review screens. State and rules live in useVoiceRecorder; this is only
// the presentation. One modal shell for both: X top-left, focus trapped,
// solid dark backdrop, flat gold controls, no glows.
import React, { useEffect, useRef } from 'react';
import { Spin } from 'antd';
import { CloseOutlined, RedoOutlined } from '@ant-design/icons';
import VoicePlayer from './VoicePlayer.jsx';
import { VOICE_COPY, VOICE_MAX_MS, VOICE_WARNING_MS, formatClock } from '../lib/voice.js';

const RING_SCALE = [0.10, 0.07, 0.04];
const RING_BASE_OPACITY = [0.18, 0.14, 0.10];
const SWIPE_DISTANCE = 120;
const SWIPE_VELOCITY = 0.8; // px per ms (800 pt/s)

const prefersReducedMotion = () => typeof window !== 'undefined' && typeof window.matchMedia === 'function'
  && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

// Concentric rings that swell with the mic level. Reads levelRef in a frame
// loop and writes styles directly, so a 30 Hz level never re-renders React.
function VoiceRings({ levelRef, live }) {
  const refs = [useRef(null), useRef(null), useRef(null)];
  const wrapRef = useRef(null);
  useEffect(() => {
    if (!live || prefersReducedMotion() || typeof requestAnimationFrame !== 'function') return undefined;
    let frame = 0;
    const tick = () => {
      const level = Math.min(1, Math.max(0, levelRef?.current || 0));
      if (wrapRef.current) wrapRef.current.dataset.idle = level < 0.05 ? 'true' : 'false';
      refs.forEach((r, i) => {
        const el = r.current;
        if (!el) return;
        el.style.transform = `scale(${1 + level * RING_SCALE[i]})`;
        el.style.opacity = String(Math.min(1, RING_BASE_OPACITY[i] + level * 0.1));
      });
      frame = requestAnimationFrame(tick);
    };
    frame = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(frame);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [live, levelRef]);
  return (
    <div ref={wrapRef} className="voice-rings" data-idle="true" aria-hidden="true">
      {[0, 1, 2].map((i) => (
        <span key={i} ref={refs[i]} className={`voice-ring voice-ring-${i + 1}`} style={{ opacity: RING_BASE_OPACITY[i] }} />
      ))}
    </div>
  );
}

export default function VoiceRecorderScreen({ recorder }) {
  const {
    phase, elapsedMs, take, note, error, levelRef, stop, discard, send,
  } = recorder;
  const rootRef = useRef(null);
  const stopRef = useRef(null);
  const playRef = useRef(null);
  const swipeRef = useRef(null);

  const capturing = phase === 'requesting' || phase === 'recording';
  const sending = phase === 'sending';
  const tooLarge = error === 'errorTooLarge';

  // Focus follows the main action: Stop while recording, Play in review (never Send).
  useEffect(() => {
    if (phase === 'recording') stopRef.current?.focus?.();
    if (phase === 'preview') playRef.current?.focus?.();
  }, [phase]);

  const onKeyDown = (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      // Recording stops to review (never discards); review discards unless a send is in flight.
      if (phase === 'recording') stop();
      else if (phase === 'requesting') discard();
      else if (!sending) discard();
      return;
    }
    if (e.key !== 'Tab') return;
    const nodes = rootRef.current?.querySelectorAll('button:not([disabled]), [tabindex="0"]');
    if (!nodes || !nodes.length) return;
    const first = nodes[0];
    const last = nodes[nodes.length - 1];
    if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
    else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
  };

  // Swipe down to discard: touch only, recorder screen only, never from a button.
  const onPointerDown = (e) => {
    if (!capturing || e.pointerType !== 'touch' || e.target.closest?.('button')) return;
    swipeRef.current = { y: e.clientY, t: Date.now(), dy: 0 };
  };
  const onPointerMove = (e) => {
    const s = swipeRef.current;
    if (!s) return;
    s.dy = Math.max(0, e.clientY - s.y);
    const content = rootRef.current?.querySelector('.voice-screen-body');
    if (content) {
      content.style.transition = 'none';
      content.style.transform = `translateY(${s.dy}px)`;
      content.style.opacity = String(Math.max(0.2, 1 - s.dy / 300));
    }
  };
  const endSwipe = () => {
    const s = swipeRef.current;
    swipeRef.current = null;
    if (!s) return;
    const content = rootRef.current?.querySelector('.voice-screen-body');
    const elapsed = Math.max(1, Date.now() - s.t);
    if (s.dy > SWIPE_DISTANCE || (s.dy > 24 && s.dy / elapsed > SWIPE_VELOCITY)) { discard(); return; }
    if (content) {
      content.style.transition = prefersReducedMotion() ? 'none' : 'transform 0.2s ease, opacity 0.2s ease';
      content.style.transform = '';
      content.style.opacity = '';
    }
  };

  const remaining = VOICE_MAX_MS - elapsedMs;
  const warning = phase === 'recording' && remaining <= VOICE_WARNING_MS;

  return (
    // eslint-disable-next-line jsx-a11y/no-noninteractive-element-interactions
    <div
      ref={rootRef}
      className="voice-screen"
      role="dialog"
      aria-modal="true"
      aria-label="Voice message recorder"
      onKeyDown={onKeyDown}
      onPointerDown={onPointerDown}
      onPointerMove={onPointerMove}
      onPointerUp={endSwipe}
      onPointerCancel={endSwipe}
    >
      <button
        type="button"
        className="voice-screen-close"
        aria-label={capturing ? 'Close recorder' : 'Discard recording'}
        disabled={sending}
        onClick={discard}
      >
        <CloseOutlined aria-hidden="true" />
      </button>

      <div className="voice-screen-body">
        {capturing && (
          <>
            <p className="voice-screen-prompt">Say what&apos;s on your heart</p>
            <div className="voice-stage">
              <VoiceRings levelRef={levelRef} live={phase === 'recording'} />
              {phase === 'requesting' ? (
                <span className="voice-stop-btn voice-stop-btn-wait" role="img" aria-label="Waiting for microphone access">
                  <Spin size="small" />
                </span>
              ) : (
                <button ref={stopRef} type="button" className="voice-stop-btn" aria-label="Stop recording" onClick={() => stop()}>
                  <span className="voice-stop-square" aria-hidden="true" />
                </button>
              )}
            </div>
            {phase === 'requesting' ? (
              <div className="voice-screen-status" role="status">Waiting for microphone access</div>
            ) : (
              <div className="voice-screen-timer-wrap">
                <div className={`voice-screen-timer${warning ? ' voice-screen-timer-warning' : ''}`}>
                  <span className="voice-rec-dot" aria-hidden="true" />
                  <span className="voice-timer-text">{formatClock(elapsedMs / 1000)}</span>
                </div>
                {warning && <div className="voice-screen-left">{formatClock(Math.ceil(remaining / 1000))} left</div>}
              </div>
            )}
          </>
        )}

        {!capturing && take && (
          <>
            <VoicePlayer
              variant="review"
              src={take.url}
              durationSeconds={take.durationMs / 1000}
              playRef={playRef}
              waveform={take.waveform}
              seed="review"
            />
            <div className="voice-screen-notes">
              {sending && <div className="voice-screen-note" role="status">Sending</div>}
              {note && <div className="voice-screen-note" role="status">{note}</div>}
              {error && <div className="voice-screen-error" role="alert">{VOICE_COPY[error]}</div>}
            </div>
          </>
        )}
      </div>

      {!capturing && take && (
        <div className="voice-screen-actions">
          <button type="button" className="voice-btn-outline" aria-label="Discard recording" disabled={sending} onClick={discard}>
            Discard
          </button>
          {!tooLarge && (
            <button
              type="button"
              className="voice-btn-gold"
              aria-label={phase === 'failed' ? 'Retry sending voice message' : 'Send voice message'}
              disabled={sending}
              onClick={send}
            >
              {sending ? <><Spin size="small" /> Sending</>
                : phase === 'failed' ? <><RedoOutlined aria-hidden="true" /> Retry</> : 'Send'}
            </button>
          )}
        </div>
      )}
      {capturing && <p className="voice-screen-hint">Swipe down to discard</p>}
    </div>
  );
}
