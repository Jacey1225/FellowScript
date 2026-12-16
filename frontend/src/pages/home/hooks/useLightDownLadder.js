import { useEffect } from 'react';
import { SEC, STAGE_H } from '../lib/layout.js';
import {
  rideDuration, rideProgress, pulseY, inGap, desktopHits, phoneHits, followTarget, glideBack, SETTLE_MS,
} from '../lib/pulsePath.js';

const CANCEL_EVENTS = ['wheel', 'touchstart', 'keydown', 'pointerdown'];
const TWINKLE_FIRST_MS = 3500;
const TWINKLE_EVERY_MS = 9000;
const TWINKLE_MAX = 3;
const REDUCED_BLINK_MS = 350;

// Effect C: click or tap the star (or its label) and a pulse rides the axis,
// the view follows it, the rail or dock flashes as it passes each section,
// then the view glides back. Wheel, touch, keys or a pointer press cancel the
// scroll-follow. Reduced motion: the axis blinks once and nothing scrolls.
export function useLightDownLadder(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    const q = (sel) => root.querySelector(sel);
    const star = q('#ladder .star');
    const starBtn = q('.starbtn');
    const label = q('#labelbtn');
    const pulse = q('#pulse');
    const line = q('#pl');
    const grad = q('#pg');
    const glow = q('#pg1');
    const head = q('#pg2');
    const lit = q('#axis-lit');
    const fillRect = q('#fillrect');
    const mark = q('.fm');
    const gutterPulse = q('#gpulse');
    const gutter = q('#gutter');
    const stage = q('#stage');
    const footer = q('#foot');
    const secEls = SEC.map(([k]) => q(`#${k}`));
    if (!star || !starBtn || !pulse || !stage || secEls.some((e) => !e)) return undefined;
    const { prefs } = rt;
    const rails = Array.from(root.querySelectorAll('#rail li'));
    const docks = Array.from(root.querySelectorAll('#dock a'));

    let pulsing = false;
    let clicked = false;
    let following = false;
    let raf = 0;
    const timers = new Set();
    const later = (fn, ms) => { const id = setTimeout(() => { timers.delete(id); fn(); }, ms); timers.add(id); return id; };
    const jump = (y) => window.scrollTo({ top: y, behavior: 'instant' });
    const flash = (el, ms = 450) => { if (!el) return; el.classList.add('flash'); later(() => el.classList.remove('flash'), ms); };
    const twinkle = () => { star.classList.remove('twinkle'); void star.getBoundingClientRect(); star.classList.add('twinkle'); };
    const stopFollowing = () => { following = false; };

    const finishBack = () => { following = false; pulsing = false; };

    function glide(start) {
      const from = window.scrollY;
      const t1 = performance.now();
      const back = (n) => {
        if (!following) { pulsing = false; return; }
        const { y, done } = glideBack(from, start, n - t1);
        jump(y);
        if (!done) raf = requestAnimationFrame(back); else finishBack();
      };
      back(t1);
    }

    function sendLight() {
      if (pulsing) return;
      pulsing = true;
      clicked = true;
      twinkle();
      const pf = prefs.current;
      if (pf.reduced) {
        lit.setAttribute('stroke-width', 3);
        lit.style.filter = 'brightness(1.6)';
        fillRect.setAttribute('height', STAGE_H);
        later(() => { lit.setAttribute('stroke-width', 1); lit.style.filter = ''; pulsing = false; }, REDUCED_BLINK_MS);
        return;
      }
      following = true;
      const start = window.scrollY;
      const hit = new Set();
      const t0 = performance.now();
      const mobile = pf.mobile;
      const duration = rideDuration(mobile);
      const tabs = mobile ? docks : rails;
      const stageTop = stage.getBoundingClientRect().top + window.scrollY;
      let head0 = 0;
      let head1 = 0;
      let gutTop = 0;
      let docTops = [];
      if (mobile) {
        head0 = starBtn.getBoundingClientRect().top + window.scrollY + 30;
        head1 = footer.getBoundingClientRect().top + window.scrollY;
        gutTop = gutter.getBoundingClientRect().top + window.scrollY;
        gutterPulse.style.opacity = 1;
      } else {
        pulse.setAttribute('opacity', 1);
      }
      const z = rt.s.z;

      const step = (now) => {
        const { t, e } = rideProgress(now - t0, duration);
        let docY;
        if (mobile) {
          docY = head0 + (head1 - head0) * e;
          gutterPulse.style.transform = `translateY(${docY - gutTop - 80}px)`;
          docTops = secEls.map((el) => el.getBoundingClientRect().top + window.scrollY);
          phoneHits(docY, docTops, hit).forEach((i) => { hit.add(i); flash(tabs[i], 600); });
        } else {
          const y = pulseY(e);
          docY = stageTop + y * z;
          const gap = inGap(y);
          line.setAttribute('stroke-opacity', gap ? 0 : 1);
          line.setAttribute('y1', y - 190); line.setAttribute('y2', y);
          grad.setAttribute('y1', y - 190); grad.setAttribute('y2', y);
          glow.setAttribute('cy', y); head.setAttribute('cy', y);
          glow.setAttribute('opacity', gap ? 0.15 : 0.28);
          desktopHits(y, hit).forEach((i) => { hit.add(i); flash(tabs[i], 600); });
        }
        if (following) jump(followTarget(start, docY, window.innerHeight));
        if (t < 1) { raf = requestAnimationFrame(step); return; }
        pulse.setAttribute('opacity', 0);
        gutterPulse.style.opacity = 0;
        flash(mark, 700);
        // settle on the footer mark, then glide back to where the visitor started
        later(() => { if (!following) { pulsing = false; return; } glide(start); }, SETTLE_MS);
      };
      step(t0);
    }

    CANCEL_EVENTS.forEach((ev) => window.addEventListener(ev, stopFollowing, { passive: true, capture: true }));
    starBtn.addEventListener('click', sendLight);
    if (label) label.addEventListener('click', sendLight);

    // The star twinkles a few times by itself as a hint, until it has been used.
    let hints = 0;
    const hint = () => {
      if (clicked || hints >= TWINKLE_MAX || prefs.current.reduced) return;
      hints += 1;
      twinkle();
      later(() => star.classList.remove('twinkle'), 900);
      later(hint, TWINKLE_EVERY_MS);
    };
    later(hint, TWINKLE_FIRST_MS);

    return () => {
      CANCEL_EVENTS.forEach((ev) => window.removeEventListener(ev, stopFollowing, { capture: true }));
      starBtn.removeEventListener('click', sendLight);
      if (label) label.removeEventListener('click', sendLight);
      if (raf) cancelAnimationFrame(raf);
      timers.forEach((id) => clearTimeout(id));
      timers.clear();
      following = false;
      pulsing = false;
    };
  }, [rt]);
}
