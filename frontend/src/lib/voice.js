// Task 20261128-chat-voice-messages. Pure rules and the two small network calls
// for voice messages (chat attachment kind `voice`). Mirrors
// api/backend/interactions/voice_messages.py; the client limits are advisory,
// the server enforces them.
import { API } from '../config.js';
import { isDesktopApp } from './desktopScope.js';

export const VOICE_KIND = 'voice';
export const VOICE_FEATURE = 'voice_messages';
export const VOICE_LABEL = 'Voice message';
// The server stores exactly this as `text` (for clients that predate the kind).
// It is set on the optimistic bubble too (lost-ack matching compares text) and
// is never rendered.
export const VOICE_FALLBACK_TEXT = 'Voice message (update FellowScript to play it)';
export const VOICE_UPLOAD_TYPE = 'audio/mp4';
// Never request or probe bare 'audio/mp4' for recording: Chrome can put Opus
// in it, which iOS cannot play.
export const VOICE_RECORDER_TYPE = 'audio/mp4;codecs=mp4a.40.2';
export const VOICE_BITS_PER_SECOND = 64000;
export const VOICE_MIN_MS = 1000;
export const VOICE_MAX_MS = 300000;
export const VOICE_WARNING_MS = 30000;
export const VOICE_MAX_BYTES = 10 * 1024 * 1024;

export const VOICE_COPY = Object.freeze({
  unsupported: "This browser can't record voice messages. You can still play them. To record, use Safari, Chrome or Edge on Mac, Windows or Android, or the iPhone app.",
  deniedWeb: 'Microphone access is blocked. Allow the microphone for this site in your browser settings, then try again.',
  deniedDesktop: 'Microphone access is off. In System Settings, open Privacy & Security, then Microphone, and turn on FellowScript.',
  noMic: 'No microphone found. Connect one and try again.',
  micFailed: "Couldn't start the microphone. Close other apps using it and try again.",
  wrongFormat: "Recording isn't working in this browser.",
  tooShort: 'That recording was too short.',
  reachedLimit: 'Reached the 5 minute limit.',
  interrupted: 'Recording stopped. You can send or discard it.',
  notSent: 'Voice message not sent.',
  errorNetwork: "Couldn't send. Check your connection and try again.",
  errorRate: 'Too many uploads. Wait a moment, then try again.',
  errorUnavailable: "Voice messages aren't available right now.",
  errorTooLarge: 'That recording is too large to send.',
  playFailed: "Couldn't play. Tap to retry.",
  playOffline: "You're offline. Tap to retry.",
  playUnsupported: "This browser can't play this voice message.",
  removed: 'Voice message removed',
});

// 'ok' | 'unsupported' (shown disabled with an explanation) | 'hidden' (a
// desktop shell built without the microphone entitlement).
export function recordingSupport() {
  if (typeof window === 'undefined') return 'hidden';
  if (isDesktopApp() && window.__FELLOWSCRIPT_VOICE__ !== true) return 'hidden';
  const Recorder = window.MediaRecorder;
  const hasMic = !!(typeof navigator !== 'undefined' && navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
  if (!hasMic || !Recorder || typeof Recorder.isTypeSupported !== 'function') return 'unsupported';
  return Recorder.isTypeSupported(VOICE_RECORDER_TYPE) ? 'ok' : 'unsupported';
}

// A started recorder must report AAC in MP4. Safari may omit the codecs part.
export function isAacMp4(mimeType) {
  const type = String(mimeType || '').toLowerCase().replace(/\s+/g, '');
  if (type !== 'audio/mp4' && !type.startsWith('audio/mp4;')) return false;
  const codecs = /;codecs="?([^";]+)/.exec(type);
  return !codecs || codecs[1].split(',').every((c) => c.startsWith('mp4a'));
}

export function micErrorCopy(err) {
  const name = err && err.name;
  if (name === 'NotAllowedError' || name === 'SecurityError') {
    return isDesktopApp() ? VOICE_COPY.deniedDesktop : VOICE_COPY.deniedWeb;
  }
  if (name === 'NotFoundError' || name === 'OverconstrainedError') return VOICE_COPY.noMic;
  return VOICE_COPY.micFailed;
}

// An upload-url / S3 failure -> the failed-state error key.
export function uploadErrorKind(err) {
  const status = err && err.status;
  if (status === 429) return 'errorRate';
  if (status === 503 || (status === 400 && /not available/i.test(err.message || ''))) return 'errorUnavailable';
  return 'errorNetwork';
}

// Whole seconds from attachment meta, or null when missing or unusable.
export function durationFromMeta(meta) {
  const ms = meta && meta.duration_ms;
  return Number.isFinite(ms) && ms > 0 ? ms / 1000 : null;
}

export function formatClock(seconds) {
  if (!Number.isFinite(seconds) || seconds < 0) return '--:--';
  const s = Math.floor(seconds);
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

export function spokenDuration(seconds) {
  const s = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const m = Math.floor(s / 60);
  const rest = s % 60;
  const unit = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
  if (!m) return unit(rest, 'second');
  return rest ? `${unit(m, 'minute')} ${unit(rest, 'second')}` : unit(m, 'minute');
}

export function voiceAriaLabel(message) {
  const who = message.mine ? 'You' : (message.sender || 'Someone');
  const total = durationFromMeta(message.attachmentMeta);
  return `${who}: voice message${total === null ? '' : `, ${spokenDuration(total)}`}`;
}

// A fresh playback URL for a stored voice message. Resolves { url } or
// { removed: true } (uniform 404); throws on anything else.
export async function fetchVoiceUrl(userId, messageId) {
  const res = await fetch(
    `${API}/message/voice-url/${encodeURIComponent(userId)}/${encodeURIComponent(messageId)}`,
    { credentials: 'include', cache: 'no-store' },
  );
  if (res.status === 404) return { removed: true };
  if (!res.ok) throw new Error(`voice url HTTP ${res.status}`);
  const body = await res.json();
  if (!body || typeof body.attachment_url !== 'string' || !body.attachment_url) {
    throw new Error('voice url response had no url');
  }
  return { url: body.attachment_url };
}

// Report one message. True only when the server accepted it.
export async function reportVoiceMessage({ messageId, inThread, senderId, reason, detail = '' }) {
  try {
    const res = await fetch(`${API}/reports/`, {
      method: 'POST',
      credentials: 'include',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        content_type: inThread ? 'thread_message' : 'message',
        content_id: messageId,
        reported_user_id: senderId || '',
        reason,
        detail,
      }),
    });
    return res.ok;
  } catch (err) {
    console.error('Failed to report voice message:', err);
    return false;
  }
}

// Release the local audio of optimistic / failed voice bubbles that are about
// to be dropped from state.
export function revokeVoiceUrls(list) {
  (list || []).forEach((m) => {
    const url = m && m.attachmentKind === VOICE_KIND && m.retryAttachment && m.retryAttachment.localUrl;
    if (url && typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(url);
  });
}
