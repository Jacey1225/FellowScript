// Task 20261128-chat-voice-messages. Composer pieces for voice messages: the
// mic button and the idle notice. State lives in useVoiceRecorder. Task
// 20261204-voice-design-f moved the recorder and review UI to
// VoiceRecorderScreen.jsx (the composer row no longer shows a voice bar).
import React from 'react';
import { Button } from 'antd';
import { AudioOutlined, CloseOutlined } from '@ant-design/icons';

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
