// Task 20261128-chat-voice-messages. Composer pieces for voice messages: the
// mic button, the bar that replaces the input row while a take exists, and the
// idle notice. State lives in useVoiceRecorder.
import React, { useEffect, useRef } from 'react';
import { Button, Spin } from 'antd';
import { AudioOutlined, DeleteOutlined, SendOutlined, RedoOutlined, CloseOutlined } from '@ant-design/icons';
import VoicePlayer from './VoicePlayer.jsx';
import { VOICE_COPY, VOICE_MAX_MS, VOICE_WARNING_MS, formatClock } from '../lib/voice.js';

export const VoiceMicButton = React.forwardRef(function VoiceMicButton({ unsupported, onClick }, ref) {
  return (
    <Button
      ref={ref}
      type="text"
      icon={<AudioOutlined />}
      className="voice-mic-btn"
      aria-label={unsupported ? 'Record voice message, unavailable in this browser' : 'Record voice message'}
      aria-disabled={unsupported || undefined}
      onClick={onClick}
      style={{ color: 'rgba(255,198,26,0.75)', flexShrink: 0, width: 44, height: 44, opacity: unsupported ? 0.4 : 1 }}
    />
  );
});

export function VoiceNotice({ notice, onDismiss }) {
  if (!notice) return null;
  return (
    <div className="voice-notice" role="alert">
      <span>{notice}</span>
      <button type="button" className="voice-icon-btn" aria-label="Dismiss" onClick={onDismiss}>
        <CloseOutlined aria-hidden="true" />
      </button>
    </div>
  );
}

export function VoiceRecorderBar({ recorder }) {
  const { phase, elapsedMs, take, note, error, stop, discard, send } = recorder;
  const stopRef = useRef(null);
  const playRef = useRef(null);

  // Focus follows the main action: Stop while recording, Play in preview (never Send).
  useEffect(() => {
    if (phase === 'recording') stopRef.current?.focus?.();
    if (phase === 'preview') playRef.current?.focus?.();
  }, [phase]);

  const remaining = VOICE_MAX_MS - elapsedMs;
  const warning = phase === 'recording' && remaining <= VOICE_WARNING_MS;
  const capturing = phase === 'requesting' || phase === 'recording';

  return (
    // eslint-disable-next-line jsx-a11y/no-noninteractive-element-interactions
    <div
      className="chat-input-bar voice-bar"
      role="group"
      aria-label="Voice message recorder"
      onKeyDown={(e) => {
        // Escape stops to preview; it never discards.
        if (e.key === 'Escape' && phase === 'recording') { e.preventDefault(); e.stopPropagation(); stop(); }
      }}
    >
      <button
        type="button"
        className="voice-icon-btn voice-trash-btn"
        aria-label={capturing ? 'Cancel recording' : 'Discard recording'}
        onClick={discard}
      >
        <DeleteOutlined aria-hidden="true" />
      </button>

      <div className="voice-bar-main">
        {phase === 'requesting' && <span className="voice-bar-status">Waiting for microphone access</span>}
        {phase === 'recording' && (
          <>
            <div className="voice-recording">
              <span className="voice-rec-dot" aria-hidden="true" />
              <span className={`voice-timer${warning ? ' voice-timer-warning' : ''}`}>
                {formatClock(elapsedMs / 1000)}
                {warning && ` · ${formatClock(Math.ceil(remaining / 1000))} left`}
              </span>
            </div>
            <div className="voice-limit-track" aria-hidden="true">
              <div style={{ width: `${Math.min(100, (elapsedMs / VOICE_MAX_MS) * 100)}%` }} />
            </div>
          </>
        )}
        {take && (
          <>
            <VoicePlayer src={take.url} durationSeconds={take.durationMs / 1000} playRef={playRef} />
            {phase === 'sending' && <div className="voice-bar-status" role="status">Sending</div>}
            {note && <div className="voice-bar-status">{note}</div>}
            {error && <div className="voice-error" role="alert">{VOICE_COPY[error]}</div>}
          </>
        )}
      </div>

      {phase === 'recording' && (
        <button ref={stopRef} type="button" className="voice-icon-btn voice-primary-btn" aria-label="Stop recording" onClick={() => stop()}>
          <span className="voice-stop-square" aria-hidden="true" />
        </button>
      )}
      {phase === 'preview' && (
        <Button type="primary" shape="circle" icon={<SendOutlined />} className="voice-send-btn" aria-label="Send voice message" onClick={send} />
      )}
      {phase === 'sending' && <span className="voice-icon-btn" aria-hidden="true"><Spin size="small" /></span>}
      {phase === 'failed' && error !== 'errorTooLarge' && (
        <button type="button" className="voice-icon-btn voice-primary-btn" aria-label="Retry sending voice message" onClick={send}>
          <RedoOutlined aria-hidden="true" />
        </button>
      )}
    </div>
  );
}
