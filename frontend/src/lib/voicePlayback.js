// Task 20261128-chat-voice-messages. One voice player at a time, across message
// bubbles and the recorder preview. An owner is any object with pause().
let current = null;
const startListeners = new Set();

export function claimPlayback(owner) {
  if (current && current !== owner) current.pause();
  current = owner;
  startListeners.forEach((fn) => fn(owner));
}

export function releasePlayback(owner) {
  if (current === owner) current = null;
}

export function pauseAllPlayback() {
  if (current) current.pause();
  current = null;
}

// Told whenever playback starts (the recorder stops and keeps its take).
export function onPlaybackStart(fn) {
  startListeners.add(fn);
  return () => { startListeners.delete(fn); };
}
