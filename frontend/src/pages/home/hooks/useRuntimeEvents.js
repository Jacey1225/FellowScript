import { useEffect } from 'react';
import { useIsoLayoutEffect } from './useIsoLayoutEffect.js';
import { getScroller } from '../lib/scroller.js';
import { readPrefs, watchPrefs, stageScale } from '../lib/motionPrefs.js';

// Motion preferences: reads the media queries before first paint, toggles the
// .rm class (reduced motion) on the root, and keeps prefs fresh on change.
export function useMotionPrefs(rt) {
  useIsoLayoutEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    const apply = () => {
      rt.prefs.current = readPrefs(window);
      root.classList.toggle('rm', rt.prefs.current.reduced);
      rt.sched.request(true);
    };
    apply();
    return watchPrefs(window, apply);
  }, [rt]);
}

// Design scale: sets --z (window width / 1440 on desktop and tablet, 1 on phones).
export function useScaleVar(rt) {
  useIsoLayoutEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    const size = () => {
      rt.s.z = stageScale(window.innerWidth, rt.prefs.current.mobile);
      root.style.setProperty('--z', String(rt.s.z));
    };
    size();
    const onResize = () => { size(); rt.sched.request(true); };
    window.addEventListener('resize', onResize);
    return () => window.removeEventListener('resize', onResize);
  }, [rt]);
}

// Pointer position (mouse only), scroll and load all ask the scheduler for a frame.
export function useRuntimeEvents(rt) {
  useEffect(() => {
    const { s, sched } = rt;
    const onMove = (e) => {
      if (e.pointerType === 'mouse') { s.mx = e.clientX; s.my = e.clientY; s.havePtr = true; }
      sched.request();
    };
    const onLeave = () => { s.havePtr = false; };
    const onScroll = () => sched.request();
    const onLoad = () => sched.request(true);
    window.addEventListener('pointermove', onMove, { passive: true });
    document.addEventListener('mouseleave', onLeave);
    const offScroll = getScroller().onScroll(onScroll);
    window.addEventListener('load', onLoad);
    sched.request(true);
    return () => {
      window.removeEventListener('pointermove', onMove);
      document.removeEventListener('mouseleave', onLeave);
      offScroll();
      window.removeEventListener('load', onLoad);
      sched.stop();
    };
  }, [rt]);
}
