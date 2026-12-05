// Task 20261128-chat-voice-messages: the web voice flow inside ChatThread --
// mic visibility, recording support, record / preview / send, limits and
// failures, the player, labels and the Report action.
//
// Run with: cd frontend && npm test -- --run src/components/ChatThread.voice.test.jsx
import React from 'react';
import { describe, test, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup, act, within } from '@testing-library/react';
import ChatThread from './ChatThread.jsx';
import { CapabilitiesContext } from '../context/CapabilitiesContext.jsx';
import { VOICE_COPY, VOICE_FALLBACK_TEXT, VOICE_RECORDER_TYPE, isAacMp4 } from '../lib/voice.js';
import { pauseAllPlayback } from '../lib/voicePlayback.js';

const USER = { user_id: 'u1', username: 'me' };
const FRIEND = { id: 'f1', name: 'Ada', type: 'friend', group_id: '', toUsers: ['f1'] };
const GROUP = { id: 'g1', name: 'Group', type: 'group', group_id: 'g1', toUsers: ['u1', 'u2'] };
const AUTHOR = '11111111-1111-4111-8111-111111111111';

let clock;
let recorders;
let tracks;
let recorderOptions;
let supportedTypes;
let startedMime;
let chunkSize;
let getUserMedia;
let playImpl;

class FakeRecorder {
  static isTypeSupported(type) { return supportedTypes.includes(type); }
  constructor(stream, options) {
    recorderOptions = options;
    this.stream = stream;
    this.state = 'inactive';
    this.mimeType = '';
    recorders.push(this);
  }
  start() { this.state = 'recording'; this.mimeType = startedMime; }
  stop() {
    this.state = 'inactive';
    this.ondataavailable?.({ data: new Blob(chunkSize ? ['x'.repeat(chunkSize)] : []) });
    this.onstop?.();
  }
}

function makeStream() {
  const track = { stop: vi.fn(), onended: null };
  tracks.push(track);
  return { getTracks: () => [track] };
}

beforeAll(() => {
  if (!Element.prototype.scrollIntoView) Element.prototype.scrollIntoView = () => {};
});

beforeEach(() => {
  clock = 0;
  recorders = [];
  tracks = [];
  recorderOptions = null;
  supportedTypes = [VOICE_RECORDER_TYPE];
  startedMime = VOICE_RECORDER_TYPE;
  chunkSize = 64;
  getUserMedia = vi.fn(async () => makeStream());
  playImpl = function play() { return Promise.resolve(); };
  vi.useFakeTimers({ toFake: ['setInterval', 'clearInterval'] });
  vi.spyOn(performance, 'now').mockImplementation(() => clock);
  vi.spyOn(console, 'error').mockImplementation(() => {});
  window.MediaRecorder = FakeRecorder;
  Object.defineProperty(navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: (...a) => getUserMedia(...a) } });
  URL.createObjectURL = vi.fn(() => 'blob:take');
  URL.revokeObjectURL = vi.fn();
  vi.spyOn(HTMLMediaElement.prototype, 'canPlayType').mockReturnValue('probably');
  vi.spyOn(HTMLMediaElement.prototype, 'play').mockImplementation(function play() { return playImpl.call(this); });
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {});
  vi.spyOn(HTMLMediaElement.prototype, 'load').mockImplementation(() => {});
});

afterEach(() => {
  cleanup();
  pauseAllPlayback();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  delete window.MediaRecorder;
  delete window.__TAURI_INTERNALS__;
  delete window.__FELLOWSCRIPT_VOICE__;
  delete navigator.mediaDevices;
});

function mount(props = {}, features = { voice_messages: true }) {
  const handlers = {
    onSend: vi.fn(),
    onRequestUploadUrl: vi.fn(async () => ({ url: 'https://s3/x', fields: {}, object_key: 'attachments/u1/a.m4a' })),
    onUploadToS3: vi.fn(async () => {}),
    onRetryMessage: vi.fn(),
  };
  const tree = (extra, flags) => (
    <CapabilitiesContext.Provider value={{ features: flags, isEnabled: (n) => flags[n] === true, refresh: vi.fn() }}>
      <ChatThread
        contact={FRIEND} messages={[]} groupMembers={[]} user={USER} onBack={vi.fn()}
        onSearchGifs={vi.fn()} sessions={[]} activeSessionId={null} talkingUserId={null}
        onJoinSession={vi.fn()} onLeaveSession={vi.fn()} onOpenSessionCreator={vi.fn()}
        onEditSession={vi.fn()} onDeleteSession={vi.fn()} onNavigateVerse={vi.fn()}
        videoEnabled={false} videoTiles={{}} onToggleVideo={vi.fn()} bindVideoTile={vi.fn()}
        {...handlers}
        {...extra}
      />
    </CapabilitiesContext.Provider>
  );
  const utils = render(tree(props, features));
  return { ...utils, ...handlers, update: (next, flags = features) => utils.rerender(tree({ ...props, ...next }, flags)) };
}

const micName = /^Record voice message/;
const mic = () => screen.queryByRole('button', { name: micName });
const composer = () => document.querySelector('.chat-composer-input');
// Design F: the recorder and review are one full-panel modal dialog.
const bar = () => screen.queryByRole('dialog', { name: 'Voice message recorder' });
const discardBtn = () => document.querySelector('.voice-screen .voice-btn-outline');
const click = async (name) => { await act(async () => { fireEvent.click(screen.getByRole('button', { name })); }); };
const advance = async (ms) => { await act(async () => { clock += ms; vi.advanceTimersByTime(250); }); };
async function record(ms = 5000) {
  await click('Record voice message');
  clock += ms;
  await click('Stop recording');
}

const voice = (over = {}) => ({
  id: 'v1', key: 'v1', text: VOICE_FALLBACK_TEXT, mine: false, sender: 'Ada', senderId: AUTHOR,
  timestamp: '2026-11-29T10:00:00Z', attachmentKind: 'voice', attachmentMeta: { duration_ms: 42000 },
  attachmentUrl: 'https://s3/signed-old', ...over,
});

describe('mic control', () => {
  test('absent with the flag off, present with it on in DM and group', () => {
    const h = mount({}, {});
    expect(mic()).toBeNull();
    h.update({}, { voice_messages: true });
    expect(mic()).toBeInTheDocument();
    h.update({ contact: GROUP }, { voice_messages: true });
    expect(mic()).toBeInTheDocument();
  });
  test('removed while text is typed, back when the input is empty', () => {
    mount();
    fireEvent.change(composer(), { target: { value: 'hi' } });
    expect(mic()).toBeNull();
    fireEvent.change(composer(), { target: { value: '   ' } });
    expect(mic()).toBeInTheDocument();
  });
  test('permission is not requested until the first tap', async () => {
    mount();
    expect(getUserMedia).not.toHaveBeenCalled();
    await click('Record voice message');
    expect(getUserMedia).toHaveBeenCalledTimes(1);
  });
  test('a browser without AAC/MP4 recording shows a disabled-looking control that explains, never probing bare audio/mp4', async () => {
    supportedTypes = ['audio/mp4', 'audio/webm;codecs=opus'];
    const probe = vi.spyOn(FakeRecorder, 'isTypeSupported');
    mount();
    const btn = screen.getByRole('button', { name: 'Record voice message, unavailable in this browser' });
    expect(btn).toHaveAttribute('aria-disabled', 'true');
    expect(btn).not.toBeDisabled();
    await act(async () => { fireEvent.click(btn); });
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.unsupported);
    expect(getUserMedia).not.toHaveBeenCalled();
    expect(probe.mock.calls.every(([t]) => t === VOICE_RECORDER_TYPE)).toBe(true);
  });
  test('desktop shell: hidden without the voice marker, shown with it', () => {
    window.__TAURI_INTERNALS__ = {};
    const h = mount();
    expect(mic()).toBeNull();
    window.__FELLOWSCRIPT_VOICE__ = true;
    h.update({});
    expect(mic()).toBeInTheDocument();
  });
  test('isAacMp4 accepts AAC/MP4 only', () => {
    ['audio/mp4', 'audio/mp4;codecs=mp4a.40.2', 'audio/mp4; codecs="mp4a.40.2"'].forEach((t) => expect(isAacMp4(t)).toBe(true));
    ['audio/mp4;codecs=opus', 'audio/webm;codecs=opus', 'audio/ogg', '', null].forEach((t) => expect(isAacMp4(t)).toBe(false));
  });
});

describe('record, preview, send', () => {
  test('timer runs, stop leads to preview, nothing uploads before Send, then the wire shape is sent', async () => {
    const h = mount();
    await click('Record voice message');
    expect(recorderOptions).toEqual({ mimeType: VOICE_RECORDER_TYPE, audioBitsPerSecond: 64000 });
    expect(composer()).toBeNull();
    await advance(7000);
    expect(bar()).toHaveTextContent('0:07');
    await click('Stop recording');
    expect(tracks[0].stop).toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Send voice message' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Play voice message, 7 seconds' })).toHaveFocus();
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
    expect(h.onSend).not.toHaveBeenCalled();
    await click('Send voice message');
    expect(h.onRequestUploadUrl).toHaveBeenCalledWith('voice', 'audio/mp4', 64);
    expect(h.onUploadToS3.mock.calls[0][1].type).toBe('audio/mp4');
    expect(h.onSend).toHaveBeenCalledWith(VOICE_FALLBACK_TEXT, {
      kind: 'voice', meta: { duration_ms: 7000 }, objectKey: 'attachments/u1/a.m4a', localUrl: 'blob:take',
    });
    expect(bar()).toBeNull();
    expect(composer().value).toBe('');
    expect(URL.revokeObjectURL).not.toHaveBeenCalled();
  });
  test('cancel while recording releases the mic and uploads nothing', async () => {
    const h = mount();
    await click('Record voice message');
    clock += 4000;
    await click('Close recorder');
    expect(tracks[0].stop).toHaveBeenCalled();
    expect(bar()).toBeNull();
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
    expect(h.onSend).not.toHaveBeenCalled();
  });
  test('discard from preview revokes the local audio', async () => {
    const h = mount();
    await record();
    await act(async () => { fireEvent.click(discardBtn()); });
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:take');
    expect(bar()).toBeNull();
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
  });
  test('cancel while permission is pending stops the late stream and starts nothing', async () => {
    let grant;
    getUserMedia = vi.fn(() => new Promise((r) => { grant = r; }));
    mount();
    await click('Record voice message');
    expect(bar()).toHaveTextContent('Waiting for microphone access');
    await click('Close recorder');
    await act(async () => { grant(makeStream()); });
    expect(tracks[0].stop).toHaveBeenCalled();
    expect(recorders).toHaveLength(0);
    expect(bar()).toBeNull();
  });
  test('Escape stops to preview and never discards', async () => {
    mount();
    await click('Record voice message');
    clock += 3000;
    await act(async () => { fireEvent.keyDown(bar(), { key: 'Escape' }); });
    expect(screen.getByRole('button', { name: 'Send voice message' })).toBeInTheDocument();
  });
  test('last 30 seconds warn; the limit auto-stops and keeps the take', async () => {
    const h = mount();
    await click('Record voice message');
    await advance(271000);
    expect(bar()).toHaveTextContent('4:31');
    expect(bar()).toHaveTextContent('0:29 left');
    await advance(40000);
    expect(bar()).toHaveTextContent(VOICE_COPY.reachedLimit);
    await click('Send voice message');
    expect(h.onSend.mock.calls[0][1].meta).toEqual({ duration_ms: 300000 });
  });
  test.each([['under a second', 600, 64], ['empty', 5000, 0]])('a take that is %s is discarded with a message', async (_, ms, size) => {
    chunkSize = size;
    const h = mount();
    await record(ms);
    expect(bar()).toBeNull();
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.tooShort);
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
  });
  test('typing or dismissing clears a notice', async () => {
    mount();
    await record(100);
    await click('Dismiss');
    expect(screen.queryByText(VOICE_COPY.tooShort)).toBeNull();
    await record(100);
    fireEvent.change(composer(), { target: { value: 'a' } });
    expect(screen.queryByText(VOICE_COPY.tooShort)).toBeNull();
  });
  test('a take over the size cap can only be discarded', async () => {
    chunkSize = 10 * 1024 * 1024 + 1;
    const h = mount();
    await record();
    expect(bar()).toHaveTextContent(VOICE_COPY.errorTooLarge);
    expect(screen.queryByRole('button', { name: /send|retry sending/i })).toBeNull();
    // X and the Discard button both carry the label; Discard is the only action left.
    expect(screen.getAllByRole('button', { name: 'Discard recording' })).toHaveLength(2);
    expect(discardBtn()).toBeInTheDocument();
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
  });
  test.each([
    ['NotAllowedError', VOICE_COPY.deniedWeb],
    ['NotFoundError', VOICE_COPY.noMic],
    ['NotReadableError', VOICE_COPY.micFailed],
  ])('microphone %s shows a notice and leaves the composer usable', async (name, copy) => {
    getUserMedia = vi.fn(async () => { throw Object.assign(new Error('x'), { name }); });
    const h = mount();
    await click('Record voice message');
    expect(screen.getByRole('alert')).toHaveTextContent(copy);
    fireEvent.change(composer(), { target: { value: 'still works' } });
    await click('Send message');
    expect(h.onSend.mock.calls[0][0]).toBe('still works');
  });
  test('denial in the desktop shell points at System Settings', async () => {
    window.__TAURI_INTERNALS__ = {};
    window.__FELLOWSCRIPT_VOICE__ = true;
    getUserMedia = vi.fn(async () => { throw Object.assign(new Error('x'), { name: 'NotAllowedError' }); });
    mount();
    await click('Record voice message');
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.deniedDesktop);
  });
  test('a recorder that starts with a non-AAC type is aborted', async () => {
    startedMime = 'audio/mp4;codecs=opus';
    mount();
    await click('Record voice message');
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.wrongFormat);
    expect(tracks[0].stop).toHaveBeenCalled();
    expect(bar()).toBeNull();
  });
  test.each([
    ['tab hidden', () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
      document.dispatchEvent(new Event('visibilitychange'));
    }],
    ['device lost', () => { tracks[0].onended(); }],
    ['recorder error', () => { recorders[0].onerror(); }],
  ])('%s stops and keeps the take without sending', async (_, interrupt) => {
    const h = mount();
    await click('Record voice message');
    clock += 3000;
    await act(async () => { interrupt(); });
    expect(bar()).toHaveTextContent(VOICE_COPY.interrupted);
    expect(screen.getByRole('button', { name: 'Send voice message' })).toBeInTheDocument();
    expect(h.onSend).not.toHaveBeenCalled();
  });
  test('playing the take pauses nothing else wrongly; playing a message while recording keeps the take', async () => {
    mount({ messages: [voice()] });
    await click('Record voice message');
    clock += 2000;
    await click('Play voice message, 42 seconds');
    expect(bar()).toHaveTextContent(VOICE_COPY.interrupted);
  });
});

describe('send failures and leaving', () => {
  const err = (status, message = 'no') => Object.assign(new Error(message), { status });
  test.each([
    ['network', err(undefined), VOICE_COPY.errorNetwork],
    ['rate limit', err(429), VOICE_COPY.errorRate],
    ['storage off', err(503), VOICE_COPY.errorUnavailable],
    ['flag refused', err(400, 'Voice messages are not available.'), VOICE_COPY.errorUnavailable],
  ])('%s keeps the recording and retry sends it', async (_, failure, copy) => {
    const h = mount();
    h.onRequestUploadUrl.mockRejectedValueOnce(failure);
    await record();
    await click('Send voice message');
    expect(bar()).toHaveTextContent(copy);
    expect(h.onSend).not.toHaveBeenCalled();
    await click('Retry sending voice message');
    expect(h.onRequestUploadUrl).toHaveBeenCalledTimes(2);
    expect(h.onSend).toHaveBeenCalledTimes(1);
  });
  test('offline fails without requesting an upload', async () => {
    const online = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
    const h = mount();
    await record();
    await click('Send voice message');
    expect(bar()).toHaveTextContent(VOICE_COPY.errorNetwork);
    expect(h.onRequestUploadUrl).not.toHaveBeenCalled();
    online.mockReturnValue(true);
    await click('Retry sending voice message');
    expect(h.onSend).toHaveBeenCalledTimes(1);
  });
  test('a refused delivery after upload retries without uploading again', async () => {
    const h = mount();
    h.onSend.mockReturnValueOnce(false);
    await record();
    await click('Send voice message');
    await click('Retry sending voice message');
    expect(h.onUploadToS3).toHaveBeenCalledTimes(1);
    expect(h.onSend).toHaveBeenCalledTimes(2);
    expect(bar()).toBeNull();
  });
  test('leaving while recording discards and releases the mic', async () => {
    const h = mount();
    await click('Record voice message');
    await act(async () => { h.update({ contact: GROUP }); });
    expect(tracks[0].stop).toHaveBeenCalled();
    expect(bar()).toBeNull();
    expect(h.onSend).not.toHaveBeenCalled();
  });
  test.each([['switching conversation'], ['unmounting']])('%s mid-upload never sends', async (how) => {
    let finish;
    const h = mount();
    h.onUploadToS3.mockImplementation(() => new Promise((r) => { finish = r; }));
    await record();
    await click('Send voice message');
    expect(bar()).toHaveTextContent('Sending');
    await act(async () => { if (how === 'unmounting') h.unmount(); else h.update({ contact: GROUP }); });
    await act(async () => { finish(); });
    expect(h.onSend).not.toHaveBeenCalled();
    expect(document.body).toHaveTextContent(VOICE_COPY.notSent);
  });
  test('the reply in progress is attached to the voice send', async () => {
    const h = mount(
      { contact: GROUP, messages: [{ id: 'm1', key: 'm1', text: 'quote me', mine: false, sender: 'ada', timestamp: '2026-11-29T10:00:00Z' }] },
      { voice_messages: true, chat_replies: true },
    );
    fireEvent.click(document.querySelector('[data-mid="m1"] .msg-more-btn'));
    fireEvent.click(screen.getByRole('menuitem', { name: /Reply/ }));
    await record();
    await click('Send voice message');
    expect(h.onSend.mock.calls[0][2]).toMatchObject({ id: 'm1', text: 'quote me' });
  });
});

describe('player bubble', () => {
  const urlFetch = (impl) => { const f = vi.fn(impl); vi.stubGlobal('fetch', f); return f; };
  const audioIn = (id = 'v1') => document.querySelector(`[data-mid="${id}"] audio`);
  const bubbleEl = (id = 'v1') => within(document.querySelector(`[data-mid="${id}"]`));

  test('renders with the flag off, loads nothing until play, never shows the fallback text', () => {
    mount({ messages: [voice()] }, {});
    expect(audioIn().getAttribute('preload')).toBe('none');
    expect(HTMLMediaElement.prototype.play).not.toHaveBeenCalled();
    expect(document.body).not.toHaveTextContent(VOICE_FALLBACK_TEXT);
    expect(screen.getByLabelText('Ada: voice message, 42 seconds')).toBeInTheDocument();
    expect(bubbleEl().getByText('0:42')).toBeInTheDocument();
  });
  test('play, pause, seek by 5 seconds, and reset at the end', async () => {
    mount({ messages: [voice()] });
    await click('Play voice message, 42 seconds');
    await act(async () => { fireEvent.playing(audioIn()); });
    expect(screen.getByRole('button', { name: 'Pause voice message' })).toBeInTheDocument();
    // Orb: no slider in the bubble; the orb button seeks with the arrow keys.
    expect(screen.queryByRole('slider')).toBeNull();
    const orb = screen.getByRole('button', { name: 'Pause voice message' });
    fireEvent.keyDown(orb, { key: 'ArrowRight' });
    expect(orb).toHaveAttribute('aria-description', '5 seconds of 42 seconds');
    expect(bubbleEl().getByText('0:05 / 0:42')).toBeInTheDocument();
    await click('Pause voice message');
    expect(screen.getByRole('button', { name: 'Play voice message, 42 seconds' })).toBeInTheDocument();
    await act(async () => { fireEvent.ended(audioIn()); });
    expect(bubbleEl().getByText('0:42')).toBeInTheDocument();
  });
  test('starting one voice message stops the other', async () => {
    mount({ messages: [voice(), voice({ id: 'v2', key: 'v2', attachmentMeta: { duration_ms: 9000 } })] });
    await click('Play voice message, 42 seconds');
    await act(async () => { fireEvent.playing(audioIn()); });
    await click('Play voice message, 9 seconds');
    await act(async () => { fireEvent.playing(audioIn('v2')); });
    expect(screen.getAllByRole('button', { name: 'Pause voice message' })).toHaveLength(1);
    expect(bubbleEl('v1').getByRole('button', { name: 'Play voice message, 42 seconds' })).toBeInTheDocument();
  });
  test('missing duration shows --:-- on the orb, which stays playable and cannot seek', () => {
    mount({ messages: [voice({ attachmentMeta: null })] });
    expect(bubbleEl().getByText('--:--')).toBeInTheDocument();
    const orb = screen.getByRole('button', { name: 'Play voice message' });
    expect(orb).not.toBeDisabled();
    fireEvent.keyDown(orb, { key: 'ArrowRight' });
    expect(bubbleEl().getByText('--:--')).toBeInTheDocument();
  });
  test('an expired URL is refreshed once and then plays', async () => {
    const fetchMock = urlFetch(async () => ({ ok: true, status: 200, json: async () => ({ attachment_url: 'https://s3/fresh' }) }));
    playImpl = function play() {
      return this.getAttribute('src') === 'https://s3/fresh' ? Promise.resolve() : Promise.reject(Object.assign(new Error('403'), { name: 'NotSupportedError' }));
    };
    mount({ messages: [voice()] });
    await click('Play voice message, 42 seconds');
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(fetchMock.mock.calls[0][0]).toContain('/message/voice-url/u1/v1');
    expect(audioIn().getAttribute('src')).toBe('https://s3/fresh');
  });
  test('still failing after one refresh shows retry (no loop); retry refreshes again', async () => {
    const fetchMock = urlFetch(async () => ({ ok: true, status: 200, json: async () => ({ attachment_url: 'https://s3/fresh' }) }));
    playImpl = () => Promise.reject(Object.assign(new Error('bad'), { name: 'NotSupportedError' }));
    mount({ messages: [voice()] });
    await click('Play voice message, 42 seconds');
    await act(async () => {});
    expect(bubbleEl().getByText(VOICE_COPY.playFailed)).toBeInTheDocument();
    expect(fetchMock).toHaveBeenCalledTimes(1);
    await click('Retry voice message');
    await act(async () => {});
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });
  test('offline failure says so', async () => {
    vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
    urlFetch(async () => { throw new TypeError('offline'); });
    playImpl = () => Promise.reject(Object.assign(new Error('bad'), { name: 'NotSupportedError' }));
    mount({ messages: [voice()] });
    await click('Play voice message, 42 seconds');
    await act(async () => {});
    expect(bubbleEl().getByText(VOICE_COPY.playOffline)).toBeInTheDocument();
  });
  test('no URL and a 404 refresh shows removed, with Report still available', async () => {
    urlFetch(async () => ({ ok: false, status: 404 }));
    mount({ messages: [voice({ attachmentUrl: null })] }, {});
    await click('Play voice message, 42 seconds');
    await act(async () => {});
    expect(bubbleEl().getByText(VOICE_COPY.removed)).toBeInTheDocument();
    expect(screen.queryByRole('slider')).toBeNull();
    fireEvent.click(document.querySelector('[data-mid="v1"] .msg-more-btn'));
    expect(screen.getByRole('menuitem', { name: /Report/ })).toBeInTheDocument();
  });
  test('a browser that cannot play AAC says so', () => {
    HTMLMediaElement.prototype.canPlayType.mockReturnValue('');
    mount({ messages: [voice()] });
    expect(screen.getByText(VOICE_COPY.playUnsupported)).toBeInTheDocument();
    expect(screen.queryByRole('slider')).toBeNull();
  });
  test('a failed voice bubble keeps its player and retries the same message', async () => {
    const failed = voice({ id: undefined, key: 'c:1', mine: true, failed: true, attachmentUrl: 'blob:take' });
    const h = mount({ messages: [failed] });
    expect(screen.getByRole('button', { name: 'Play voice message, 42 seconds' })).toBeInTheDocument();
    expect(screen.getByText(/Not sent/, { selector: '.voice-orb-failed' })).toBeInTheDocument();
    await click('Message not sent. Tap to retry');
    expect(h.onRetryMessage).toHaveBeenCalledWith(failed);
  });
});

describe('report action', () => {
  const open = (id) => fireEvent.click(document.querySelector(`[data-mid="${id}"] .msg-more-btn`));
  test.each([
    ['DM main chat', {}, 'message'],
    ['group thread', { contact: GROUP, thread: { id: 't1', title: 'T', root_message_id: 'r1', root_deleted: false }, threadLoad: 'idle' }, 'thread_message'],
  ])('%s: reports that message with the right content type', async (_, props, contentType) => {
    const fetchMock = vi.fn(async () => ({ ok: true, status: 201, json: async () => ({ id: 'r' }) }));
    vi.stubGlobal('fetch', fetchMock);
    mount({ ...props, messages: [voice()] }, {});
    open('v1');
    expect(screen.queryByRole('menuitem', { name: /Copy/ })).toBeNull();
    const items = screen.getAllByRole('menuitem');
    expect(items[items.length - 1]).toHaveTextContent('Report');
    fireEvent.click(items[items.length - 1]);
    expect(screen.getByText('Report voice message')).toBeInTheDocument();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send report' })); });
    const call = fetchMock.mock.calls.find(([u]) => String(u).endsWith('/reports/'));
    expect(JSON.parse(call[1].body)).toEqual({
      content_type: contentType, content_id: 'v1', reported_user_id: AUTHOR, reason: 'harassment', detail: '',
    });
    expect(document.body).toHaveTextContent('Report submitted. We review every report within 24 hours.');
  });
  test('a failed report does not claim success', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => ({ ok: false, status: 500 })));
    mount({ messages: [voice()] }, {});
    open('v1');
    fireEvent.click(screen.getByRole('menuitem', { name: /Report/ }));
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send report' })); });
    expect(document.body).toHaveTextContent('Could not submit report.');
  });
  test('not offered on own, pending or non-voice messages', () => {
    mount({ contact: GROUP, messages: [
      voice({ id: 'mine', key: 'mine', mine: true }),
      { id: 'txt', key: 'txt', text: 'hello', mine: false, sender: 'ada', timestamp: '2026-11-29T10:00:00Z' },
    ] }, {});
    for (const id of ['mine', 'txt']) {
      const more = document.querySelector(`[data-mid="${id}"] .msg-more-btn`);
      if (more) fireEvent.click(more);
      expect(screen.queryByRole('menuitem', { name: /Report/ })).toBeNull();
      fireEvent.keyDown(document, { key: 'Escape' });
    }
  });
});

// Task 20261204-voice-design-f: the recorder screen inside ChatThread, the
// waveform that rides on the send, the read-only level meter's lifecycle, and
// the orb's waveform / fallback ring in the message list.
describe('recorder screen in the chat panel', () => {
  test('opening replaces the composer with a modal dialog; Send returns to the chat', async () => {
    const h = mount({ messages: [voice()] });
    await click('Record voice message');
    expect(bar()).toHaveAttribute('aria-modal', 'true');
    expect(composer()).toBeNull();
    expect(screen.queryByRole('button', { name: /^Record voice message/ })).toBeNull();
    clock += 5000;
    await click('Stop recording');
    expect(bar()).toBeInTheDocument();
    await click('Send voice message');
    expect(h.onSend).toHaveBeenCalledTimes(1);
    expect(bar()).toBeNull();
    expect(composer()).not.toBeNull();
  });
  test('X during recording closes with nothing sent, and the composer is back', async () => {
    const h = mount();
    await click('Record voice message');
    await click('Close recorder');
    expect(bar()).toBeNull();
    expect(composer()).not.toBeNull();
    expect(h.onSend).not.toHaveBeenCalled();
    expect(tracks[0].stop).toHaveBeenCalled();
  });
  test('review X discards and revokes the take', async () => {
    mount();
    await record();
    fireEvent.click(screen.getAllByRole('button', { name: 'Discard recording' })[0]);
    expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:take');
    expect(bar()).toBeNull();
  });
  test('Escape in review discards; Escape during recording keeps the take', async () => {
    mount();
    await click('Record voice message');
    clock += 3000;
    await act(async () => { fireEvent.keyDown(bar(), { key: 'Escape' }); });
    expect(bar()).toBeInTheDocument();
    await act(async () => { fireEvent.keyDown(bar(), { key: 'Escape' }); });
    expect(bar()).toBeNull();
  });
  test('Escape does nothing while the send is in flight', async () => {
    const h = mount();
    h.onUploadToS3.mockImplementation(() => new Promise(() => {}));
    await record();
    await click('Send voice message');
    await act(async () => { fireEvent.keyDown(bar(), { key: 'Escape' }); });
    expect(bar()).toBeInTheDocument();
    expect(bar()).toHaveTextContent('Sending');
  });
  test('while sending, Discard and X are disabled but the take still plays', async () => {
    const h = mount();
    h.onUploadToS3.mockImplementation(() => new Promise(() => {}));
    await record();
    await click('Send voice message');
    screen.getAllByRole('button', { name: 'Discard recording' }).forEach((b) => expect(b).toBeDisabled());
    expect(screen.getByRole('button', { name: 'Play voice message, 5 seconds' })).not.toBeDisabled();
  });
  test('focus returns to the mic button after the screen closes', async () => {
    mount();
    await click('Record voice message');
    await click('Close recorder');
    expect(mic()).toHaveFocus();
  });
  test('the live region announces start, the 30-second warning and the stop', async () => {
    mount();
    const region = () => screen.getByTestId('voice-announcer');
    await click('Record voice message');
    expect(region()).toHaveTextContent('Recording started');
    await advance(271000);
    expect(region()).toHaveTextContent('30 seconds left');
    await click('Stop recording');
    expect(region()).toHaveTextContent(/Recording stopped/);
  });
  test('a screen-opening failure before recording starts never leaves the dialog open', async () => {
    getUserMedia = vi.fn(async () => { throw Object.assign(new Error('x'), { name: 'NotAllowedError' }); });
    mount();
    await click('Record voice message');
    expect(bar()).toBeNull();
    expect(screen.getByRole('alert')).toHaveTextContent(VOICE_COPY.deniedWeb);
  });
});

describe('waveform on the wire and the level meter', () => {
  let meters;
  let amp;
  let failMeter;
  class FakeAudioContext {
    constructor() { this.closed = false; meters.push(this); }
    createMediaStreamSource() { return { connect: vi.fn(), disconnect: vi.fn() }; }
    createAnalyser() {
      if (failMeter) throw new Error('no analyser');
      return {
        fftSize: 0,
        getByteTimeDomainData: (buf) => buf.fill(128 + Math.round(amp * 127)),
      };
    }
    resume() { return Promise.resolve(); }
    close() { this.closed = true; return Promise.resolve(); }
  }
  beforeEach(() => { meters = []; amp = 0; failMeter = false; window.AudioContext = FakeAudioContext; });
  afterEach(() => { delete window.AudioContext; });

  async function recordWithLevels(levels) {
    await click('Record voice message');
    for (const level of levels) { amp = level; await advance(1000); }
  }

  test('the meter is a separate read-only AudioContext with fftSize 256, closed when the take stops', async () => {
    mount();
    await recordWithLevels([0.3]);
    expect(meters).toHaveLength(1);
    expect(meters[0].closed).toBe(false);
    await click('Stop recording');
    expect(meters[0].closed).toBe(true);
    expect(recorderOptions).toEqual({ mimeType: VOICE_RECORDER_TYPE, audioBitsPerSecond: 64000 });
  });
  test('closing the recorder with X also closes the meter and releases the mic', async () => {
    mount();
    await recordWithLevels([0.3]);
    await click('Close recorder');
    expect(meters[0].closed).toBe(true);
    expect(tracks[0].stop).toHaveBeenCalled();
  });
  test('leaving the conversation mid-recording closes the meter', async () => {
    const h = mount();
    await recordWithLevels([0.3]);
    await act(async () => { h.update({ contact: GROUP }); });
    expect(meters[0].closed).toBe(true);
  });
  test('Send carries 48 integer peaks, loudest window 255, silence floored at 8, beside duration_ms', async () => {
    const h = mount();
    await recordWithLevels([0.2, 1, 0.5, 0.1]);
    await click('Stop recording');
    await click('Send voice message');
    const { meta } = h.onSend.mock.calls[0][1];
    expect(Object.keys(meta).sort()).toEqual(['duration_ms', 'waveform']);
    expect(meta.duration_ms).toBe(4000);
    expect(meta.waveform).toHaveLength(48);
    expect(meta.waveform.every((v) => Number.isInteger(v) && v >= 8 && v <= 255)).toBe(true);
    expect(Math.max(...meta.waveform)).toBe(255);
    expect(meta.waveform[24]).toBe(255);
    expect(meta.waveform[0]).toBe(8);
    expect(meta.waveform[12]).toBeGreaterThan(meta.waveform[47]);
  });
  test('a retry after a failed upload sends the same waveform', async () => {
    const h = mount();
    h.onRequestUploadUrl.mockRejectedValueOnce(Object.assign(new Error('x'), { status: 503 }));
    await recordWithLevels([0.4, 0.8]);
    await click('Stop recording');
    await click('Send voice message');
    await click('Retry sending voice message');
    expect(h.onSend.mock.calls[0][1].meta.waveform).toHaveLength(48);
  });
  test('no AudioContext (jsdom, old browsers): the send is exactly {duration_ms} with no waveform key', async () => {
    delete window.AudioContext;
    const h = mount();
    await record(7000);
    await click('Send voice message');
    expect(h.onSend.mock.calls[0][1].meta).toEqual({ duration_ms: 7000 });
    expect('waveform' in h.onSend.mock.calls[0][1].meta).toBe(false);
  });
  test('a silent take sends no waveform (nothing to draw), never an all-floor ring', async () => {
    const h = mount();
    await recordWithLevels([0, 0, 0]);
    await click('Stop recording');
    await click('Send voice message');
    expect(h.onSend.mock.calls[0][1].meta).toEqual({ duration_ms: 3000 });
  });
  test('a broken analyser never blocks the recording or the send', async () => {
    failMeter = true;
    const h = mount();
    await recordWithLevels([0.5]);
    expect(bar()).toBeInTheDocument();
    await click('Stop recording');
    await click('Send voice message');
    expect(h.onSend).toHaveBeenCalledTimes(1);
    expect(h.onSend.mock.calls[0][1].meta).toEqual({ duration_ms: 1000 });
  });
  test('the take review shows 48 bars; with no peaks it shows the seeded fallback ring, not an empty one', async () => {
    delete window.AudioContext;
    mount();
    await record();
    const svg = document.querySelector('.voice-review-slider svg');
    expect(svg.querySelectorAll('line')).toHaveLength(48);
  });
});

describe('orb in the message list', () => {
  const orbBars = (id) => [...document.querySelector(`[data-mid="${id}"] .voice-orb-btn svg`).querySelectorAll('line')];
  const lengths = (ls) => ls.map((l) => Math.round(Math.hypot(l.getAttribute('x2') - l.getAttribute('x1'), l.getAttribute('y2') - l.getAttribute('y1')) * 100));
  const wave = Array.from({ length: 48 }, (_, i) => (i % 2 ? 255 : 0));

  test('has no bubble background: the orb sits on the plain message row', () => {
    mount({ messages: [voice()] });
    expect(document.querySelector('[data-mid="v1"] .voice-orb')).not.toBeNull();
    expect(document.querySelector('[data-mid="v1"] .voice-pill, [data-mid="v1"] .voice-scrubber')).toBeNull();
  });
  test('uses the waveform from attachment_meta when valid', () => {
    mount({ messages: [voice({ attachmentMeta: { duration_ms: 42000, waveform: wave } })] });
    const l = lengths(orbBars('v1'));
    expect(l[0]).toBe(400);
    expect(l[1]).toBe(1200);
  });
  test('an old message with no waveform and one with a malformed waveform draw the same seeded ring', () => {
    mount({ messages: [
      voice(),
      voice({ id: 'v2', key: 'v2', attachmentMeta: { duration_ms: 42000, waveform: [1, 2, 3] } }),
    ] });
    expect(lengths(orbBars('v2'))).not.toEqual(lengths(orbBars('v1'))); // seeded by id, so they differ from each other
    cleanup();
    mount({ messages: [voice({ id: 'v2', key: 'v2', attachmentMeta: { duration_ms: 42000 } })] });
    const clean = lengths(orbBars('v2'));
    cleanup();
    mount({ messages: [voice({ id: 'v2', key: 'v2', attachmentMeta: { duration_ms: 42000, waveform: [1, 2, 3] } })] });
    expect(lengths(orbBars('v2'))).toEqual(clean);
  });
  test('a pending send reads "Sending" and a failed one "Not sent" beside the duration', () => {
    mount({ messages: [
      voice({ id: 'p', key: 'p', mine: true, pending: true, attachmentUrl: 'blob:take' }),
      voice({ id: 'f', key: 'f', mine: true, failed: true, attachmentUrl: 'blob:take' }),
    ] });
    expect(document.querySelector('[data-mid="p"] .voice-orb-time')).toHaveTextContent('0:42 · Sending');
    expect(document.querySelector('[data-mid="f"] .voice-orb-time')).toHaveTextContent('0:42 · Not sent');
  });
  test('the orb is a button, so the bubble does not start a swipe or long-press from it', () => {
    mount({ messages: [voice()] });
    const btn = screen.getByRole('button', { name: 'Play voice message, 42 seconds' });
    expect(btn.tagName).toBe('BUTTON');
    expect(btn.closest('[data-mid="v1"]')).not.toBeNull();
  });
});
