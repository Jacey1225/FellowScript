import { useRef } from 'react';
import { NEUTRAL_PREFS } from '../lib/motionPrefs.js';
import { createScheduler } from '../lib/frameScheduler.js';

// The one object every effect hook shares. Created lazily during render
// without touching window or document, so it is prerender-safe.
//   rootRef  ref for the .ladder root element
//   prefs    {current: {reduced, fine, mobile}} kept fresh by useMotionPrefs
//   sched    the shared animation-frame scheduler
//   s        shared mutable state: pointer (mx, my, havePtr), hands reach p, design scale z
export function useHomeRuntime() {
  const ref = useRef(null);
  if (!ref.current) {
    ref.current = {
      rootRef: { current: null },
      prefs: { current: NEUTRAL_PREFS },
      sched: createScheduler(),
      s: { mx: -1e4, my: -1e4, havePtr: false, p: 0, z: 1 },
    };
  }
  return ref.current;
}
