import { useEffect } from 'react';
import { lanternTarget, followStep } from '../lib/lanternTarget.js';

// Effect A: a soft gold light reveals the bright halftone angels. Mouse: it
// follows the pointer. Touch and phone: it travels down the angels with scroll.
// Reduced motion: no light layer, the angels are fully lit by CSS.
export function useLantern(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    const ladder = root && root.querySelector('#ladder');
    const lit = root && root.querySelector('#ladder .angels.lit');
    if (!ladder || !lit) return undefined;
    const { s, prefs, sched } = rt;
    let cur = null;
    let lightOn = false;

    const update = () => {
      const pf = prefs.current;
      const target = lanternTarget({
        reduced: pf.reduced, fine: pf.fine, mobile: pf.mobile, havePtr: s.havePtr,
        ptr: { x: s.mx, y: s.my }, rect: lit.getBoundingClientRect(), z: s.z, viewH: window.innerHeight,
      });
      const on = target !== null;
      if (on !== lightOn) { lightOn = on; ladder.classList.toggle('on-light', on); }
      if (!on) { cur = null; return false; }
      cur = followStep(cur, target, cur !== null);
      lit.style.setProperty('--lx', `${cur.x.toFixed(1)}px`);
      lit.style.setProperty('--ly', `${cur.y.toFixed(1)}px`);
      return true;
    };
    const off = sched.add(update);
    sched.request(true);
    return () => { off(); ladder.classList.remove('on-light'); };
  }, [rt]);
}
