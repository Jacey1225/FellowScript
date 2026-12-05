// Task 20261128-chat-voice-messages. The composer's voice recorder: permission,
// recording, preview, upload and hand-off to the ordinary send path.
//
// idle -> requesting -> recording -> preview -> sending -> idle
//                                            \-> failed (retry or discard)
//
// Rules: permission is asked only on the first tap; every take stops all mic
// tracks; nothing is uploaded before Send; leaving the conversation discards
// and releases the mic. `session` is bumped on every discard so a late
// permission grant, recorder event or upload result is ignored.
import { useState, useRef, useCallback, useEffect } from 'react';
import {
  VOICE_BITS_PER_SECOND, VOICE_COPY, VOICE_KIND, VOICE_MAX_BYTES, VOICE_MAX_MS,
  VOICE_MIN_MS, VOICE_RECORDER_TYPE, VOICE_UPLOAD_TYPE, VOICE_WARNING_MS,
  isAacMp4, micErrorCopy, recordingSupport, spokenDuration, uploadErrorKind,
} from '../lib/voice.js';
import { onPlaybackStart, pauseAllPlayback } from '../lib/voicePlayback.js';
import { binPeaks } from '../lib/voiceWave.js';

const TICK_MS = 200;
const METER_MS = 33; // ~30 Hz
const ATTACK_MS = 60;
const RELEASE_MS = 250;

const IDLE = Object.freeze({ phase: 'idle', elapsedMs: 0, take: null, note: '', error: null });

const now = () => (typeof performance !== 'undefined' && performance.now ? performance.now() : Date.now());

function stopTracks(stream) {
  stream?.getTracks?.().forEach((t) => { t.onended = null; t.stop(); });
}

// Read-only level tap on the same stream (design F rings and waveform peaks).
// It never feeds the MediaRecorder; any failure leaves the meter off and the
// recording untouched.
function openMeter(stream, live, levelRef) {
  try {
    const Ctx = typeof window !== 'undefined' && (window.AudioContext || window.webkitAudioContext);
    if (!Ctx) return;
    const ctx = new Ctx();
    const source = ctx.createMediaStreamSource(stream);
    const analyser = ctx.createAnalyser();
    analyser.fftSize = 256;
    source.connect(analyser);
    try { ctx.resume?.()?.catch?.(() => {}); } catch (err) { /* meter only */ }
    const buf = new Uint8Array(analyser.fftSize);
    let level = 0;
    const timer = setInterval(() => {
      try {
        analyser.getByteTimeDomainData(buf);
        let peak = 0;
        for (let i = 0; i < buf.length; i += 1) peak = Math.max(peak, Math.abs(buf[i] - 128) / 128);
        const tau = peak > level ? ATTACK_MS : RELEASE_MS;
        level += (peak - level) * (1 - Math.exp(-METER_MS / tau));
        levelRef.current = Math.min(1, level);
        live.samples.push({ t: now() - live.startedAt, v: peak });
      } catch (err) { /* keep recording */ }
    }, METER_MS);
    live.meter = { ctx, source, timer };
  } catch (err) {
    console.error('Level meter unavailable:', err);
  }
}

function closeMeter(live, levelRef) {
  const meter = live && live.meter;
  if (!meter) return;
  live.meter = null;
  clearInterval(meter.timer);
  try { meter.source.disconnect(); } catch (err) { /* already gone */ }
  try { meter.ctx.close?.()?.catch?.(() => {}); } catch (err) { /* already closed */ }
  if (levelRef) levelRef.current = 0;
}

export function useVoiceRecorder({ onRequestUploadUrl, onUploadToS3, onDeliver, onNotSent, resetKey }) {
  const [state, setState] = useState(IDLE);
  const [notice, setNotice] = useState('');
  const [announcement, setAnnouncement] = useState('');
  const stateRef = useRef(IDLE);
  const sessionRef = useRef(0);
  const liveRef = useRef(null); // { recorder, stream, chunks, startedAt, timer, stopping, meter, samples }
  const levelRef = useRef(0); // smoothed 0..1 mic level; read by the screen, never state
  const deps = useRef({});
  deps.current = { onRequestUploadUrl, onUploadToS3, onDeliver, onNotSent };

  const update = useCallback((next) => {
    stateRef.current = next;
    setState(next);
  }, []);

  // Release the microphone and timer; detaches handlers so nothing fires later.
  const releaseMic = useCallback(() => {
    const live = liveRef.current;
    if (!live) return;
    liveRef.current = null;
    clearInterval(live.timer);
    closeMeter(live, levelRef);
    const rec = live.recorder;
    if (rec) {
      rec.ondataavailable = null;
      rec.onstop = null;
      rec.onerror = null;
      try { if (rec.state !== 'inactive') rec.stop(); } catch (err) { console.error('Recorder stop failed:', err); }
    }
    stopTracks(live.stream);
  }, []);

  const dropTake = () => {
    const take = stateRef.current.take;
    if (take && !take.handedOff) URL.revokeObjectURL(take.url);
  };

  // Cancel / discard from any state. Nothing already uploaded is sent.
  const discard = useCallback(() => {
    sessionRef.current += 1;
    releaseMic();
    pauseAllPlayback();
    dropTake();
    update(IDLE);
    setNotice('');
  }, [releaseMic, update]);

  const finish = useCallback((session) => {
    const live = liveRef.current;
    if (!live || session !== sessionRef.current) return;
    liveRef.current = null;
    clearInterval(live.timer);
    closeMeter(live, levelRef);
    stopTracks(live.stream);
    const durationMs = Math.round(Math.min((live.stoppedAt ?? now()) - live.startedAt, VOICE_MAX_MS));
    const blob = new Blob(live.chunks, { type: VOICE_UPLOAD_TYPE });
    if (durationMs < VOICE_MIN_MS || blob.size === 0) {
      update(IDLE);
      setNotice(VOICE_COPY.tooShort);
      return;
    }
    const take = { blob, url: URL.createObjectURL(blob), durationMs, objectKey: null, handedOff: false, waveform: binPeaks(live.samples, durationMs) };
    const tooLarge = blob.size > VOICE_MAX_BYTES;
    // A stop the user did not ask for (device loss, recorder error) explains itself.
    const note = live.note ?? VOICE_COPY.interrupted;
    update({ phase: tooLarge ? 'failed' : 'preview', elapsedMs: durationMs, take, note, error: tooLarge ? 'errorTooLarge' : null });
    setAnnouncement(`Recording stopped, ${spokenDuration(durationMs / 1000)}`);
  }, [update]);

  // Stop and keep the take. `note` explains an automatic stop ('' for the user's).
  const stop = useCallback((note = '') => {
    const live = liveRef.current;
    if (!live || !live.recorder || live.stopping) return;
    live.stopping = true;
    live.note = note;
    live.stoppedAt = now();
    clearInterval(live.timer);
    try {
      // Already inactive (device loss): its data and stop events are still
      // queued, so wait for onstop rather than cut the take short.
      if (live.recorder.state !== 'inactive') live.recorder.stop(); // onstop -> finish
    } catch (err) {
      console.error('Recorder stop failed:', err);
      finish(live.session);
    }
  }, [finish]);

  const fail = useCallback((copy) => {
    sessionRef.current += 1;
    releaseMic();
    update(IDLE);
    setNotice(copy);
  }, [releaseMic, update]);

  const start = useCallback(async () => {
    if (stateRef.current.phase !== 'idle') return;
    setNotice('');
    const support = recordingSupport();
    if (support !== 'ok') {
      if (support === 'unsupported') setNotice(VOICE_COPY.unsupported);
      return;
    }
    pauseAllPlayback();
    const session = ++sessionRef.current;
    update({ ...IDLE, phase: 'requesting' });
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1 } });
    } catch (err) {
      console.error('Microphone request failed:', err);
      if (session === sessionRef.current) fail(micErrorCopy(err));
      return;
    }
    // Cancelled, or the tab was hidden, while the permission prompt was open.
    if (session !== sessionRef.current) { stopTracks(stream); return; }
    // Anything started while the prompt was open stops before capture begins.
    pauseAllPlayback();
    const live = { session, stream, recorder: null, chunks: [], startedAt: 0, timer: null, stopping: false, meter: null, samples: [] };
    liveRef.current = live;
    try {
      const recorder = new window.MediaRecorder(stream, {
        mimeType: VOICE_RECORDER_TYPE, audioBitsPerSecond: VOICE_BITS_PER_SECOND,
      });
      live.recorder = recorder;
      recorder.ondataavailable = (e) => { if (e.data && e.data.size > 0) live.chunks.push(e.data); };
      recorder.onstop = () => finish(session);
      recorder.onerror = () => stop(VOICE_COPY.interrupted);
      recorder.start();
      if (!isAacMp4(recorder.mimeType)) { fail(VOICE_COPY.wrongFormat); return; }
    } catch (err) {
      console.error('Recorder start failed:', err);
      fail(VOICE_COPY.micFailed);
      return;
    }
    stream.getTracks().forEach((t) => { t.onended = () => stop(VOICE_COPY.interrupted); });
    live.startedAt = now();
    openMeter(stream, live, levelRef);
    update({ ...IDLE, phase: 'recording' });
    setAnnouncement('Recording started');
    let warned = false;
    live.timer = setInterval(() => {
      const elapsedMs = now() - live.startedAt;
      if (elapsedMs >= VOICE_MAX_MS) { stop(VOICE_COPY.reachedLimit); return; }
      if (!warned && elapsedMs >= VOICE_MAX_MS - VOICE_WARNING_MS) {
        warned = true;
        setAnnouncement('30 seconds left');
      }
      update({ ...stateRef.current, elapsedMs });
    }, TICK_MS);
  }, [fail, finish, stop, update]);

  // Upload (once) then hand to the normal send path. Also the retry.
  const send = useCallback(async () => {
    const { phase, take, error } = stateRef.current;
    if (!take || (phase !== 'preview' && phase !== 'failed') || error === 'errorTooLarge') return;
    const session = sessionRef.current;
    const failed = (kind) => update({ ...stateRef.current, phase: 'failed', note: '', error: kind });
    update({ ...stateRef.current, phase: 'sending', note: '', error: null });
    if (typeof navigator !== 'undefined' && navigator.onLine === false) { failed('errorNetwork'); return; }
    try {
      if (!take.objectKey) {
        const info = await deps.current.onRequestUploadUrl(VOICE_KIND, VOICE_UPLOAD_TYPE, take.blob.size);
        if (session !== sessionRef.current) return;
        await deps.current.onUploadToS3(info, new File([take.blob], 'voice.m4a', { type: VOICE_UPLOAD_TYPE }));
        if (session !== sessionRef.current) return;
        take.objectKey = info.object_key;
      }
    } catch (err) {
      console.error('Voice upload failed:', err);
      if (session === sessionRef.current) failed(uploadErrorKind(err));
      return;
    }
    const delivered = deps.current.onDeliver({
      kind: VOICE_KIND, meta: take.waveform ? { duration_ms: take.durationMs, waveform: take.waveform } : { duration_ms: take.durationMs },
      objectKey: take.objectKey, localUrl: take.url,
    });
    if (delivered === false) { failed('errorNetwork'); return; }
    // The pending bubble now owns the local audio.
    take.handedOff = true;
    pauseAllPlayback();
    sessionRef.current += 1;
    update(IDLE);
  }, [update]);

  const clearNotice = useCallback(() => setNotice(''), []);

  // Playing anything while recording stops and keeps the take.
  useEffect(() => onPlaybackStart(() => {
    if (stateRef.current.phase === 'recording') stop(VOICE_COPY.interrupted);
  }), [stop]);

  // Hidden or leaving the page: keep a running take; abandon a pending request
  // so a later grant never starts recording.
  useEffect(() => {
    const interrupt = () => {
      if (stateRef.current.phase === 'requesting') discard();
      else stop(VOICE_COPY.interrupted);
    };
    const onHidden = () => { if (document.visibilityState === 'hidden') interrupt(); };
    const onPageHide = () => interrupt();
    document.addEventListener('visibilitychange', onHidden);
    window.addEventListener('pagehide', onPageHide);
    return () => {
      document.removeEventListener('visibilitychange', onHidden);
      window.removeEventListener('pagehide', onPageHide);
    };
  }, [stop, discard]);

  // Leaving the conversation (switch or unmount) discards and releases the mic.
  useEffect(() => () => {
    if (stateRef.current.phase === 'sending') deps.current.onNotSent?.();
    sessionRef.current += 1;
    releaseMic();
    pauseAllPlayback();
    dropTake();
    stateRef.current = IDLE;
    setState(IDLE);
    setNotice('');
    setAnnouncement('');
  }, [resetKey, releaseMic]);

  return { ...state, notice, announcement, levelRef, start, stop, discard, send, clearNotice };
}
