// Effect E, "be still": a small state machine, no DOM. The caller supplies
// onChange(still:boolean) and (optionally) timer functions so tests can drive it.
export const ARM_MS = 1200;       // mouse rests this long on the verse card
export const HOLD_MS = 1000;      // touch press-and-hold
export const MOVE_PX = 4;         // mouse movement beyond this resets the rest
export const SCROLL_CANCEL = 60;  // touch: scrolling this far cancels a hold in progress
export const SCROLL_CLEAR = 400;  // touch: scrolling this far clears the lit state

export function createBeStill({ onChange, setTimer = setTimeout, clearTimer = clearTimeout }) {
  let still = false;
  let armT = 0;
  let holdT = 0;
  let pos = { x: 0, y: 0 };
  let scrollAtDown = 0;

  const set = (v) => { if (v !== still) { still = v; onChange(v); } };
  const arm = () => { clearTimer(armT); armT = setTimer(() => set(true), ARM_MS); };
  const disarm = () => { clearTimer(armT); set(false); };

  return {
    get still() { return still; },
    // mouse
    pointerEnter(x, y) { pos = { x, y }; arm(); },
    pointerMove(x, y) {
      if (Math.hypot(x - pos.x, y - pos.y) > MOVE_PX) { pos = { x, y }; set(false); arm(); }
    },
    pointerLeave() { disarm(); },
    // keyboard
    focus() { arm(); },
    blur() { disarm(); },
    // touch: press and hold
    touchDown(scrollY) { scrollAtDown = scrollY; clearTimer(holdT); holdT = setTimer(() => set(true), HOLD_MS); },
    touchUp() { clearTimer(holdT); },
    // a touch that lands anywhere but the card clears it
    outsideTap() { set(false); },
    scroll(scrollY) {
      const d = Math.abs(scrollY - scrollAtDown);
      if (d > SCROLL_CANCEL) {
        clearTimer(holdT);
        if (still && d > SCROLL_CLEAR) set(false);
      }
    },
    dispose() { clearTimer(armT); clearTimer(holdT); },
  };
}
