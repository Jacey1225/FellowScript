import { useEffect } from 'react';
import { REST, targetReach, easeStep, handOffset } from '../lib/handsReach.js';

// Effect 1: the two hands reach toward each other (mouse distance, scroll on
// touch, a fixed slightly closed pose under reduced motion).
export function useHandsReach(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    const left = root && root.querySelector('#hl-l');
    const right = root && root.querySelector('#hl-r');
    const band = root && root.querySelector('#hands');
    if (!left || !right || !band) return undefined;
    const { s, prefs, sched } = rt;
    s.p = prefs.current.reduced ? REST : 0;

    const update = () => {
      const pf = prefs.current;
      const rect = band.getBoundingClientRect();
      const target = targetReach({
        reduced: pf.reduced, mobile: pf.mobile, fine: pf.fine, havePtr: s.havePtr,
        rect, ptr: { x: s.mx, y: s.my }, viewH: window.innerHeight, z: s.z,
      });
      s.p = easeStep(s.p, target, pf.reduced);
      const dx = handOffset(s.p, pf.mobile, rect.width);
      left.style.transform = `translateX(${dx}px)`;
      right.style.transform = `translateX(${-dx}px)`;
      return Math.abs(target - s.p) > 0.002;
    };
    const off = sched.add(update);
    sched.request(true);
    return () => { off(); left.style.transform = ''; right.style.transform = ''; };
  }, [rt]);
}
