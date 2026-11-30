// Task 20261128-chat-voice-messages. The one voice player, used by message
// bubbles and the recorder preview. Nothing loads until play (preload none);
// the total always comes from the stored duration (a fragmented MP4 element
// duration can be Infinity or wrong). A load failure refreshes the signed URL
// once, then offers a retry.
import React, { useState, useRef, useEffect, useCallback } from 'react';
import {
  CaretRightFilled, PauseOutlined, RedoOutlined, AudioOutlined, AudioMutedOutlined, LoadingOutlined,
} from '@ant-design/icons';
import { VOICE_COPY, fetchVoiceUrl, formatClock, spokenDuration } from '../lib/voice.js';
import { claimPlayback, releasePlayback } from '../lib/voicePlayback.js';

const SEEK_STEP_SECONDS = 5;
const PROBE_TYPE = 'audio/mp4; codecs="mp4a.40.2"';

function canPlayVoice() {
  if (typeof document === 'undefined') return true;
  const el = document.createElement('audio');
  return typeof el.canPlayType !== 'function' || el.canPlayType(PROBE_TYPE) !== '';
}

export default function VoicePlayer({ src, durationSeconds = null, userId, messageId, playRef }) {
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
    return <div className="voice-player voice-player-note">{VOICE_COPY.playUnsupported}</div>;
  }

  const busy = status === 'loading';
  const playing = status === 'playing';
  const label = busy ? 'Loading voice message'
    : playing ? 'Pause voice message'
      : `Play voice message${total === null ? '' : `, ${spokenDuration(total)}`}`;
  const started = status !== 'idle' || position > 0;
  const removed = status === 'removed';

  return (
    <div className="voice-player">
      {/* eslint-disable-next-line jsx-a11y/media-has-caption */}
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
      {removed ? (
        <div className="voice-player-removed">
          <AudioMutedOutlined aria-hidden="true" /> <em>{VOICE_COPY.removed}</em>
        </div>
      ) : (
        <div className="voice-player-row">
          <button ref={playRef} type="button" className="voice-play-btn" aria-label={status === 'error' ? 'Retry voice message' : label} onClick={toggle}>
            <span className="voice-play-disc" aria-hidden="true">
              {busy ? <LoadingOutlined />
                : playing ? <PauseOutlined />
                  : status === 'error' ? <RedoOutlined /> : <CaretRightFilled />}
            </span>
          </button>
          <div className="voice-player-main">
            <input
              type="range"
              className="voice-scrubber"
              min={0}
              max={total ?? 1}
              step="any"
              value={total === null ? 0 : position}
              disabled={total === null}
              aria-label="Seek"
              aria-valuetext={total === null ? 'Duration unknown' : `${spokenDuration(position)} of ${spokenDuration(total)}`}
              style={{ '--voice-progress': `${total ? (position / total) * 100 : 0}%` }}
              onChange={(e) => seek(Number(e.target.value))}
              onKeyDown={(e) => {
                const dir = (e.key === 'ArrowRight' || e.key === 'ArrowUp') ? 1
                  : (e.key === 'ArrowLeft' || e.key === 'ArrowDown') ? -1 : 0;
                if (!dir) return;
                e.preventDefault();
                seek(positionRef.current + dir * SEEK_STEP_SECONDS);
              }}
            />
            <div className="voice-time">
              <AudioOutlined aria-hidden="true" />
              <span>{started && total !== null ? `${formatClock(position)} / ${formatClock(total)}` : formatClock(total)}</span>
            </div>
            <div className="voice-error" aria-live="polite">{status === 'error' ? errorCopy : ''}</div>
          </div>
        </div>
      )}
    </div>
  );
}
