import { useEffect } from 'react';
import { nearestToCentre, swipeIndex } from '../lib/statColumns.js';

// Effect 4: the three stat columns. Mouse: hover or focus lights one, the
// rest dim. Touch tablet: the column nearest the middle of the screen lights
// and a tap pins it. Phone: the swiped-to card is lit and the dots follow.
export function useStatColumns(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    const box = root && root.querySelector('.cols');
    if (!box) return undefined;
    const cols = Array.from(box.querySelectorAll('.col'));
    const dots = Array.from(root.querySelectorAll('.cdots i'));
    const { prefs, sched } = rt;
    let pinned = -1;
    let current = -2;

    const setOn = (i) => {
      if (i === current) return;
      current = i;
      cols.forEach((c, k) => c.classList.toggle('on', k === i));
      box.classList.toggle('has-on', i >= 0);
    };
    const hoverMode = () => prefs.current.fine && !prefs.current.mobile;

    const cleanups = [];
    const on = (el, ev, fn, opts) => { el.addEventListener(ev, fn, opts); cleanups.push(() => el.removeEventListener(ev, fn, opts)); };
    cols.forEach((c, i) => {
      on(c, 'pointerenter', () => { if (hoverMode()) setOn(i); });
      on(c, 'focus', () => setOn(i)); // keyboard parity with hover, in every mode
      on(c, 'blur', () => setOn(pinned));
      on(c, 'click', () => {
        const pf = prefs.current;
        if (!pf.fine && !pf.mobile) { pinned = pinned === i ? -1 : i; setOn(pinned); }
      });
    });
    on(box, 'pointerleave', () => { if (hoverMode()) setOn(-1); });
    on(box, 'scroll', () => sched.request(), { passive: true });

    const update = () => {
      const pf = prefs.current;
      if (pf.mobile) {
        const i = swipeIndex(box.scrollLeft, box.scrollWidth, box.clientWidth, cols.length);
        setOn(i);
        dots.forEach((d, k) => d.classList.toggle('on', k === i));
        return false;
      }
      if (pf.fine || pinned >= 0) return false;
      const rects = cols.map((c) => c.getBoundingClientRect());
      setOn(nearestToCentre(rects, window.innerHeight));
      return false;
    };
    const off = sched.add(update);
    sched.request(true);
    return () => { off(); cleanups.forEach((f) => f()); };
  }, [rt]);
}
