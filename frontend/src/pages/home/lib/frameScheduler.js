// One requestAnimationFrame loop shared by every effect. Each registered
// update returns true while it still needs another frame.
export function createScheduler(raf, caf) {
  const doRaf = raf || ((cb) => window.requestAnimationFrame(cb));
  const doCaf = caf || ((id) => window.cancelAnimationFrame(id));
  const updates = new Set();
  let id = 0;
  let force = false;

  function frame(now) {
    id = 0;
    let more = force;
    force = false;
    updates.forEach((fn) => { if (fn(now)) more = true; });
    if (more) id = doRaf(frame);
  }

  return {
    add(fn) { updates.add(fn); return () => updates.delete(fn); },
    // request(true) forces one extra frame (resize, load).
    request(f) {
      if (f === true) force = true;
      if (!id) id = doRaf(frame);
    },
    // Cancels the pending frame only; registered updates stay (effects re-run under StrictMode).
    stop() { if (id) doCaf(id); id = 0; },
  };
}
