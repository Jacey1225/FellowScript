// Task 20261128-chat-voice-messages. The one voice player, used by message
// bubbles and the recorder preview. Nothing loads until play (preload none);
// the total always comes from the stored duration (a fragmented MP4 element
// duration can be Infinity or wrong). A load failure refreshes the signed URL
// once, then offers a retry.
//
// Task 20261204-voice-design-f: two presentations of the same player.
// variant 'orb' (chat bubble): a 76px orb, radial bars fill gold as it plays.
// variant 'review' (recorder review screen): bigger ring, tap/drag/keyboard
// scrub by angle. Playback logic is shared and unchanged.
import React, { useState, useRef, useEffect, useCallback } from 'react';
import {
  CaretRightFilled, PauseOutlined, RedoOutlined, AudioMutedOutlined, LoadingOutlined,
} from '@ant-design/icons';
import { VOICE_COPY, fetchVoiceUrl, formatClock, spokenDuration } from '../lib/voice.js';
import { claimPlayback, releasePlayback } from '../lib/voicePlayback.js';
import { angleToSeconds, resolveWaveform } from '../lib/voiceWave.js';
import VoiceRing from './VoiceRing.jsx';

const SEEK_STEP_SECONDS = 5;
const PROBE_TYPE = 'audio/mp4; codecs="mp4a.40.2"';

function canPlayVoice() {
  if (typeof document === 'undefined') return true;
  const el = document.createElement('audio');
  return typeof el.canPlayType !== 'function' || el.canPlayType(PROBE_TYPE) !== '';
}

const REVIEW_SIZE = 220;
const ORB_SIZE = 76;
const SCRUB_MIN_R = 44;
const SCRUB_MAX_R = 110;

export default function VoicePlayer({
  src, durationSeconds = null, userId, messageId, playRef, variant = 'orb', waveform = null, seed = null, sendState = null,
}) {
  const [status, setStatus] = useState('idle'); // idle|loading|playing|paused|error|removed
  const [errorCopy, setErrorCopy] = useState('');
  const [position, setPosition] = useState(0);
  const [measured, setMeasured] = useState(null);
  const [supported] = useState(canPlayVoice);
  const audioRef = useRef(null);
  const ownerRef = useRef(null);
  const refreshedRef = useRef(false);
  const recoveringRef = useRef(false);
  const wantPlayRef = useRef(false);
  const positionRef = useRef(0);
  const urlRef = useRef(src || null);
  const generationRef = useRef(0);
  const loadRef = useRef(0);
  const ringRef = useRef(null);
  const draggingRef = useRef(false);

  const total = durationSeconds ?? measured;
  const canRefresh = !!(userId && messageId);

  if (!ownerRef.current) {
    ownerRef.current = {
      pause: () => {
        wantPlayRef.current = false;
        audioRef.current?.pause();
        setStatus((s) => (s === 'playing' || s === 'loading' ? 'paused' : s));
      },
    };
  }

  // A different source or message starts clean.
  useEffect(() => {
    urlRef.current = src || null;
    refreshedRef.current = false;
    wantPlayRef.current = false;
    setStatus('idle');
  }, [src]);

  useEffect(() => {
    const owner = ownerRef.current;
    const el = audioRef.current;
    return () => {
      generationRef.current += 1;
      wantPlayRef.current = false;
      el?.pause();
      releasePlayback(owner);
    };
  }, []);

  const load = (url) => {
    const el = audioRef.current;
    urlRef.current = url;
    loadRef.current += 1;
    el.setAttribute('src', url);
    el.load?.();
  };

  const showError = () => {
    wantPlayRef.current = false;
    releasePlayback(ownerRef.current);
    const offline = typeof navigator !== 'undefined' && navigator.onLine === false;
    setErrorCopy(offline ? VOICE_COPY.playOffline : VOICE_COPY.playFailed);
    setStatus('error');
  };

  const startElement = () => {
    const el = audioRef.current;
    const loaded = loadRef.current;
    let result;
    try {
      result = el.play();
    } catch (err) {
      recover();
      return;
    }
    result?.catch?.((err) => {
      // AbortError, or a rejection for a source since replaced: not a failure.
      if (loaded !== loadRef.current || (err && err.name === 'AbortError')) return;
      if (err && err.name === 'NotAllowedError') { wantPlayRef.current = false; setStatus('paused'); return; }
      recover();
    });
  };

  // One silent URL refresh per attempt, then the visible retry state.
  async function recover() {
    if (recoveringRef.current || !wantPlayRef.current) return;
    if (!canRefresh || refreshedRef.current) { showError(); return; }
    recoveringRef.current = true;
    refreshedRef.current = true;
    const generation = generationRef.current;
    setStatus('loading');
    try {
      const result = await fetchVoiceUrl(userId, messageId);
      if (generation !== generationRef.current) return;
      if (result.removed) {
        wantPlayRef.current = false;
        releasePlayback(ownerRef.current);
        setStatus('removed');
        return;
      }
      load(result.url);
      recoveringRef.current = false;
      if (wantPlayRef.current) startElement();
    } catch (err) {
      console.error('Voice URL refresh failed:', err);
      if (generation === generationRef.current) showError();
    } finally {
      recoveringRef.current = false;
    }
  }

  const play = () => {
    const el = audioRef.current;
    if (!el) return;
    claimPlayback(ownerRef.current);
    wantPlayRef.current = true;
    const retrying = status === 'error';
    if (retrying) refreshedRef.current = false;
    setStatus('loading');
    if (!urlRef.current) { recover(); return; }
    if (retrying || el.getAttribute('src') !== urlRef.current) load(urlRef.current);
    startElement();
  };

  const toggle = () => {
    if (status === 'playing' || status === 'loading') {
      ownerRef.current.pause();
      setStatus('paused');
    } else {
      play();
    }
  };

  const seek = (value) => {
    if (total === null) return;
    const next = Math.max(0, Math.min(total, value));
    positionRef.current = next;
    setPosition(next);
    const el = audioRef.current;
    if (el && el.getAttribute('src')) {
      try { el.currentTime = next; } catch (err) { console.error('Voice seek failed:', err); }
    }
  };

  const onLoadedMetadata = () => {
    const el = audioRef.current;
    if (durationSeconds === null && Number.isFinite(el.duration) && el.duration > 0) setMeasured(el.duration);
    // Resume where the listener was (after a refresh, or a seek before load).
    if (positionRef.current > 0) {
      try { el.currentTime = positionRef.current; } catch (err) { console.error('Voice seek failed:', err); }
    }
  };

  const onTimeUpdate = () => {
    const el = audioRef.current;
    // A freshly reloaded element reports 0 until it has seeked back.
    if (status === 'loading' || !Number.isFinite(el.currentTime)) return;
    const next = total === null ? el.currentTime : Math.min(el.currentTime, total);
    positionRef.current = next;
    setPosition(next);
  };

  const onEnded = () => {
    wantPlayRef.current = false;
    releasePlayback(ownerRef.current);
    positionRef.current = 0;
    setPosition(0);
    setStatus('idle');
    const el = audioRef.current;
    if (el) el.currentTime = 0;
  };

  if (!supported) {
    return (
      <div className="voice-player voice-orb voice-orb-unsupported">
        <div className="voice-orb-btn" aria-hidden="true" style={{ opacity: 0.4 }}>
          <VoiceRing waveform={resolveWaveform({ waveform }, seed ?? messageId)} size={ORB_SIZE} inner={28} minLen={4} maxLen={12} barWidth={2} hairline={38} />
        </div>
        <div className="voice-player-note">{VOICE_COPY.playUnsupported}</div>
      </div>
    );
  }

  const busy = status === 'loading';
  const playing = status === 'playing';
  const errored = status === 'error';
  const label = busy ? 'Loading voice message'
    : playing ? 'Pause voice message'
      : `Play voice message${total === null ? '' : `, ${spokenDuration(total)}`}`;
  const started = status !== 'idle' || position > 0;
  const removed = status === 'removed';
  const bars = resolveWaveform({ waveform }, seed ?? messageId ?? 'local');
  const barPosition = errored ? 0 : position;
  const glyph = busy ? <LoadingOutlined />
    : playing ? <PauseOutlined />
      : errored ? <RedoOutlined /> : <CaretRightFilled />;
  const audio = (
    // eslint-disable-next-line jsx-a11y/media-has-caption
    <audio
      ref={audioRef}
      preload="none"
      src={src || undefined}
      onPlaying={() => { refreshedRef.current = false; if (wantPlayRef.current) setStatus('playing'); }}
      onWaiting={() => { if (wantPlayRef.current) setStatus('loading'); }}
      onPause={() => {
        // Paused from outside (media keys, system interruption).
        const el = audioRef.current;
        if (status !== 'playing' || !el.paused || el.ended) return;
        wantPlayRef.current = false;
        setStatus('paused');
      }}
      onLoadedMetadata={onLoadedMetadata}
      onTimeUpdate={onTimeUpdate}
      onEnded={onEnded}
      onError={() => recover()}
    />
  );

  if (removed) {
    return (
      <div className="voice-player voice-orb voice-orb-removed">
        {audio}
        <div className="voice-orb-btn voice-orb-removed-ring" aria-hidden="true">
          <svg width={ORB_SIZE} height={ORB_SIZE} viewBox={`0 0 ${ORB_SIZE} ${ORB_SIZE}`} focusable="false">
            <circle cx={ORB_SIZE / 2} cy={ORB_SIZE / 2} r="38" fill="none" strokeWidth="1" className="voice-ring-hairline" />
          </svg>
          <AudioMutedOutlined className="voice-orb-removed-glyph" />
        </div>
        <div className="voice-player-removed"><em>{VOICE_COPY.removed}</em></div>
      </div>
    );
  }

  const clockText = started && total !== null ? `${formatClock(position)} / ${formatClock(total)}` : formatClock(total);

  if (variant === 'review') {
    const seekBy = (delta) => seek(positionRef.current + delta);
    const onRingKeyDown = (e) => {
      if (total === null) return;
      const step = total * 0.1;
      const map = {
        ArrowLeft: -SEEK_STEP_SECONDS, ArrowDown: -SEEK_STEP_SECONDS,
        ArrowRight: SEEK_STEP_SECONDS, ArrowUp: SEEK_STEP_SECONDS,
        PageDown: -step, PageUp: step,
      };
      if (e.key === 'Home') { e.preventDefault(); seek(0); return; }
      if (e.key === 'End') { e.preventDefault(); seek(total); return; }
      if (map[e.key] === undefined) return;
      e.preventDefault();
      seekBy(map[e.key]);
    };
    const scrubFromPointer = (e, start) => {
      const el = ringRef.current;
      if (!el || total === null) return;
      const rect = el.getBoundingClientRect();
      if (!rect.width) return;
      const scale = REVIEW_SIZE / rect.width;
      const dx = (e.clientX - (rect.left + rect.width / 2)) * scale;
      const dy = (e.clientY - (rect.top + rect.height / 2)) * scale;
      const r = Math.hypot(dx, dy);
      if (start && (r < SCRUB_MIN_R || r > SCRUB_MAX_R)) return;
      if (start) {
        draggingRef.current = true;
        try { el.setPointerCapture?.(e.pointerId); } catch (err) { /* synthetic pointer */ }
      }
      seek(angleToSeconds(dx, dy, total));
    };
    return (
      <div className="voice-player voice-review-player">
        {audio}
        <div className="voice-review-ring" style={{ width: REVIEW_SIZE, height: REVIEW_SIZE }}>
          {/* The ring is the slider; Play stays a separate button on top of it. */}
          {/* eslint-disable-next-line jsx-a11y/no-noninteractive-tabindex */}
          <div
            ref={ringRef}
            className="voice-review-slider"
            role="slider"
            tabIndex={0}
            aria-label="Seek"
            aria-valuemin={0}
            aria-valuemax={total === null ? 0 : Math.round(total)}
            aria-valuenow={Math.round(position)}
            aria-valuetext={total === null ? 'Duration unknown' : `${spokenDuration(position)} of ${spokenDuration(total)}`}
            onKeyDown={onRingKeyDown}
            onPointerDown={(e) => scrubFromPointer(e, true)}
            onPointerMove={(e) => { if (draggingRef.current) scrubFromPointer(e, false); }}
            onPointerUp={() => { draggingRef.current = false; }}
            onPointerCancel={() => { draggingRef.current = false; }}
          >
            <VoiceRing waveform={bars} position={barPosition} duration={total || 0} size={REVIEW_SIZE} inner={64} minLen={6} maxLen={28} barWidth={3} />
          </div>
          <button ref={playRef} type="button" className="voice-review-play" aria-label={errored ? 'Retry voice message' : label} onClick={toggle}>
            <span className="voice-play-disc voice-play-disc-lg" aria-hidden="true">{glyph}</span>
          </button>
        </div>
        <div className={`voice-review-time${started ? ' voice-review-time-started' : ''}`}>{clockText}</div>
        <div className="voice-error" aria-live="polite">{errored ? errorCopy : ''}</div>
      </div>
    );
  }

  // Orb (chat bubble). Tap toggles; ArrowLeft/Right seek 5 s while focused.
  const onOrbKeyDown = (e) => {
    const dir = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0;
    if (!dir || total === null) return;
    e.preventDefault();
    seek(positionRef.current + dir * SEEK_STEP_SECONDS);
  };
  const sendNote = sendState === 'sending' ? ' · Sending' : sendState === 'failed' ? ' · Not sent' : '';
  return (
    <div className="voice-player voice-orb">
      {audio}
      <button
        ref={playRef}
        type="button"
        className="voice-orb-btn"
        aria-label={errored ? 'Retry voice message' : label}
        aria-keyshortcuts="ArrowLeft ArrowRight"
        aria-description={total === null ? undefined : (started ? `${spokenDuration(position)} of ${spokenDuration(total)}` : undefined)}
        onClick={toggle}
        onKeyDown={onOrbKeyDown}
      >
        <VoiceRing waveform={bars} position={barPosition} duration={total || 0} size={ORB_SIZE} inner={28} minLen={4} maxLen={12} barWidth={2} hairline={38} />
        <span className="voice-play-disc voice-play-disc-orb" aria-hidden="true">{glyph}</span>
      </button>
      <div className="voice-orb-time">
        {clockText}
        {sendState === 'failed' ? <span className="voice-orb-failed">{sendNote}</span> : sendNote}
      </div>
      <div className="voice-error" aria-live="polite">{errored ? errorCopy : ''}</div>
    </div>
  );
}
