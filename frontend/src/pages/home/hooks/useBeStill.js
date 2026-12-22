import { useEffect } from 'react';
import { getScroller } from '../lib/scroller.js';
import { createBeStill } from '../lib/beStill.js';

// Effect E: rest the mouse on the verse card (or focus it) for 1.2 s and it
// warms to gold; moving more than 4px resets. Touch: press and hold for 1 s;
// it stays until a tap elsewhere or scrolling far away. Reduced motion: the
// same change with no fade (the CSS removes the transition).
export function useBeStill(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    const verse = root && root.querySelector('#verse');
    if (!verse) return undefined;
    const { prefs } = rt;
    const machine = createBeStill({ onChange: (on) => verse.classList.toggle('still', on) });
    const mouse = (e) => e.pointerType === 'mouse' && prefs.current.fine;

    const cleanups = [];
    const on = (el, ev, fn, opts) => { el.addEventListener(ev, fn, opts); cleanups.push(() => el.removeEventListener(ev, fn, opts)); };
    on(verse, 'pointerenter', (e) => { if (mouse(e)) machine.pointerEnter(e.clientX, e.clientY); });
    on(verse, 'pointermove', (e) => { if (mouse(e)) machine.pointerMove(e.clientX, e.clientY); });
    on(verse, 'pointerleave', (e) => { if (mouse(e)) machine.pointerLeave(); });
    on(verse, 'focus', () => { if (prefs.current.fine) machine.focus(); });
    on(verse, 'blur', () => machine.blur());
    on(verse, 'pointerdown', (e) => { if (e.pointerType !== 'mouse') machine.touchDown(getScroller().y()); });
    ['pointerup', 'pointercancel'].forEach((ev) => on(verse, ev, () => machine.touchUp()));
    on(document, 'pointerdown', (e) => { if (e.pointerType !== 'mouse' && !verse.contains(e.target)) machine.outsideTap(); });
    cleanups.push(getScroller().onScroll(() => {
      const pf = prefs.current;
      if (!pf.fine || pf.mobile) machine.scroll(getScroller().y());
    }));

    return () => { cleanups.forEach((f) => f()); machine.dispose(); verse.classList.remove('still'); };
  }, [rt]);
}
