import { useEffect } from 'react';
import { getScroller } from '../lib/scroller.js';
import { SEC, FILL_LINE } from '../lib/layout.js';
import {
  fillY, dotY, bridgeEnds, sectionFromFill, sectionFromTops, scrollProgress, nodesLit,
} from '../lib/axisProgress.js';

// Effect 2: the gold axis thread. Desktop: the line fills to 55% of the
// viewport, a dot rides it, the hands pull the broken axis together and the
// rail shows the current section. Phone: a left gutter line fills with page
// progress and lights a node per section; the dock shows the same section.
export function useAxisThread(rt) {
  useEffect(() => {
    const root = rt.rootRef.current;
    if (!root) return undefined;
    const q = (sel) => root.querySelector(sel);
    const stage = q('#stage');
    const rect = q('#fillrect');
    const dot = q('#axis-dot');
    const brTop = q('#br-top');
    const brBot = q('#br-bot');
    const gutter = q('#gutter');
    const gutFill = q('#gutter .gfill');
    const dockFill = q('#dockfill');
    const nodes = Array.from(root.querySelectorAll('#gutter .gn'));
    const rails = Array.from(root.querySelectorAll('#rail li'));
    const docks = Array.from(root.querySelectorAll('#dock a'));
    const secEls = SEC.map(([k]) => root.querySelector(`#${k}`));
    if (!stage || !rect || secEls.some((e) => !e)) return undefined;
    const { s, prefs, sched } = rt;
    let lastSec = '';
    let nodeTops = [];

    const markCurrent = (sec) => {
      rails.forEach((li) => {
        const on = li.dataset.s === sec;
        li.classList.toggle('on', on);
        const a = li.firstElementChild;
        if (a) { if (on) a.setAttribute('aria-current', 'location'); else a.removeAttribute('aria-current'); }
      });
      docks.forEach((a) => {
        const on = a.dataset.s === sec;
        a.classList.toggle('on', on);
        if (on) a.setAttribute('aria-current', 'location'); else a.removeAttribute('aria-current');
      });
    };

    const update = () => {
      const pf = prefs.current;
      const sc = getScroller();
      const viewH = sc.viewH();
      const sr = stage.getBoundingClientRect();
      const fill = fillY({ viewH, stageTop: sr.top, z: s.z, reduced: pf.reduced });
      rect.setAttribute('height', Math.max(0, fill));
      const dy = dotY(fill, pf.reduced);
      dot.setAttribute('cy', dy === null ? 0 : dy);
      dot.style.opacity = dy === null ? 0 : 1;
      const { topY2, botY2 } = bridgeEnds(fill, s.p, pf.reduced);
      brTop.setAttribute('y2', topY2);
      brBot.setAttribute('y2', botY2);

      const sec = pf.mobile
        ? sectionFromTops(secEls.map((el) => el.getBoundingClientRect().top), viewH)
        : sectionFromFill((viewH * FILL_LINE - sr.top) / s.z);
      if (sec !== lastSec) { lastSec = sec; markCurrent(sec); }

      const prog = scrollProgress(sc.y(), sc.height(), viewH);
      if (gutFill) gutFill.style.height = `${(pf.reduced ? 1 : prog) * 100}%`;
      if (pf.mobile && gutter) {
        nodeTops = secEls.map((el) => el.offsetTop - 72 + 10);
        nodes.forEach((n, i) => { n.style.top = `${nodeTops[i]}px`; });
        const lit = nodesLit(nodeTops, gutter.offsetHeight, prog, pf.reduced);
        nodes.forEach((n, i) => n.classList.toggle('on', lit[i]));
      }
      if (dockFill) dockFill.style.width = `${prog * 100}%`;
      return false;
    };
    const off = sched.add(update);
    sched.request(true);
    return off;
  }, [rt]);
}
