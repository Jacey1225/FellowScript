// @vitest-environment node
// Task 20261128-chat-voice-messages: the wire contract shared by the backend,
// the web client and the iOS client. Reads the shipped sources, so a change to
// one side without the others fails here.
//
// Run with: cd frontend && npm test -- --run src/lib/voiceContract.test.js
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { describe, test, expect } from 'vitest';
import * as web from './voice.js';
import { WAVE_BARS, validWaveform } from './voiceWave.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const read = (rel) => fs.readFileSync(path.join(ROOT, rel), 'utf8');

const py = read('api/backend/interactions/voice_messages.py');
const swift = read('FellowScript/FellowScript/Chat/VoiceMessageSupport.swift');
const config = JSON.parse(read('api/config/chat.json')).voice_messages;
const pyConst = (name) => new RegExp(`^${name} = "([^"]*)"`, 'm').exec(py)?.[1];
const swiftString = (name) => new RegExp(`static let ${name} = "([^"]*)"`).exec(swift)?.[1];
const swiftNumber = (name) => {
  const raw = new RegExp(`static let ${name} = ([0-9_.* ]+)`).exec(swift)?.[1];
  if (!raw) return undefined;
  return raw.split('*').reduce((acc, part) => acc * Number(part.replace(/_/g, '').trim()), 1);
};

describe('voice message wire contract', () => {
  test('kind, flag, label, fallback text and upload content type match on all three', () => {
    expect([web.VOICE_KIND, swiftString('kind')]).toEqual([pyConst('KIND'), pyConst('KIND')]);
    expect([web.VOICE_FEATURE, swiftString('featureFlag')]).toEqual([pyConst('FLAG'), pyConst('FLAG')]);
    expect([web.VOICE_LABEL, swiftString('label')]).toEqual([pyConst('LABEL'), pyConst('LABEL')]);
    expect([web.VOICE_FALLBACK_TEXT, swiftString('fallbackText')])
      .toEqual([pyConst('FALLBACK_TEXT'), pyConst('FALLBACK_TEXT')]);
    expect([web.VOICE_UPLOAD_TYPE, swiftString('contentType')])
      .toEqual([pyConst('CONTENT_TYPE'), pyConst('CONTENT_TYPE')]);
  });

  test('duration and size limits match the server config', () => {
    expect([web.VOICE_MIN_MS, swiftNumber('minDurationMs')]).toEqual([config.min_duration_ms, config.min_duration_ms]);
    expect([web.VOICE_MAX_MS, swiftNumber('maxDurationMs')]).toEqual([config.max_duration_ms, config.max_duration_ms]);
    expect([web.VOICE_MAX_BYTES, swiftNumber('maxBytes')]).toEqual([10 * 1024 * 1024, 10 * 1024 * 1024]);
    expect([web.VOICE_BITS_PER_SECOND, swiftNumber('bitRate')]).toEqual([64000, 64000]);
    const attachments = read('api/backend/interactions/attachments.py');
    expect(attachments).toMatch(/"voice": \{\s*"max_size_mb": 10,\s*"allowed_mime": \{"audio\/mp4"\},/);
  });

  test('both clients use the same meta key, playback route, URL field and report types', () => {
    const route = read('api/routes/messaging.py');
    const webSrc = read('frontend/src/lib/voice.js');
    const iosNet = read('FellowScript/FellowScript/Services/NetworkService+Voice.swift');
    expect(route).toContain('"/voice-url/{user_id}/{message_id}"');
    expect(webSrc).toContain('/message/voice-url/');
    expect(iosNet).toContain('/message/voice-url/');
    for (const src of [webSrc, iosNet]) {
      expect(src).toContain('attachment_url');
      expect(src).toContain('thread_message');
      expect(src).toContain('reported_user_id');
      expect(src).toContain('content_id');
    }
    expect(py).toContain('{"duration_ms": min(duration, cfg.max_duration_ms)}');
    // Design F: the recorder adds `waveform` to the meta only when it has peaks, so
    // a take without them still sends exactly {duration_ms}.
    const hook = read('frontend/src/hooks/useVoiceRecorder.js');
    expect(hook).toMatch(/meta: take\.waveform \? \{ duration_ms: take\.durationMs, waveform: take\.waveform \} : \{ duration_ms: take\.durationMs \}/);
    expect(py).toContain('waveform = _sanitize_waveform(meta.get("waveform"))');
    expect(read('FellowScript/FellowScript/Models/Models.swift')).toContain('case durationMs = "duration_ms"');
    expect(read('FellowScript/FellowScript/Chat/MessageAttachments.swift'))
      .toContain('return ["duration_ms": durationMs ?? 0]');
  });

  test('the waveform is 48 integers 0..255 on web and server, and a bad one is never accepted by the web validator', () => {
    expect(WAVE_BARS).toBe(Number(/^WAVEFORM_BARS = (\d+)/m.exec(py)[1]));
    expect(WAVE_BARS).toBe(48);
    expect(validWaveform(Array(48).fill(0))).not.toBeNull();
    expect(validWaveform(Array(48).fill(255))).not.toBeNull();
    for (const bad of [Array(47).fill(1), Array(49).fill(1), Array(48).fill(256), Array(48).fill(-1),
      Array(48).fill(1.5), Array(48).fill('1'), Array(48).fill(null), null, undefined, 'x', {}]) {
      expect(validWaveform(bad)).toBeNull();
    }
    // Same bounds the server enforces (ints 0..255, no bool).
    expect(py).toMatch(/v < 0 or v > 255/);
  });

  test('shared user-facing copy is identical on web and iOS', () => {
    for (const key of ['micFailed', 'tooShort', 'reachedLimit', 'interrupted', 'notSent', 'errorNetwork',
      'errorRate', 'errorUnavailable', 'errorTooLarge', 'playFailed', 'playOffline', 'removed']) {
      expect([key, swiftString(key)]).toEqual([key, web.VOICE_COPY[key]]);
    }
  });

  test('privacy manifest, usage strings and desktop microphone config are declared', () => {
    expect(read('FellowScript/FellowScript/PrivacyInfo.xcprivacy')).toContain('NSPrivacyCollectedDataTypeAudioData');
    expect(read('FellowScript/FellowScript/Info.plist'))
      .toMatch(/<key>NSMicrophoneUsageDescription<\/key>\s*<string>[^<]*voice messages[^<]*<\/string>/);
    expect(read('desktop/src-tauri/Info.plist')).toContain('NSMicrophoneUsageDescription');
    expect(read('desktop/src-tauri/Entitlements.plist')).toContain('com.apple.security.device.audio-input');
    expect(JSON.parse(read('desktop/src-tauri/tauri.conf.json')).bundle.macOS.entitlements).toBe('Entitlements.plist');
    expect(read('desktop/src-tauri/src/lib.rs')).toContain('__FELLOWSCRIPT_VOICE__');
  });
});
