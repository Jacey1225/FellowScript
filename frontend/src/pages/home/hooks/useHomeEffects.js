import { useMotionPrefs, useScaleVar, useRuntimeEvents } from './useRuntimeEvents.js';
import { useHandsReach } from './useHandsReach.js';
import { useAxisThread } from './useAxisThread.js';
import { useStatColumns } from './useStatColumns.js';
import { useLantern } from './useLantern.js';
import { useLightDownLadder } from './useLightDownLadder.js';
import { useBeStill } from './useBeStill.js';
import { useGoldEdgeReveal } from './useGoldEdgeReveal.js';
import { useSectionLinks } from './useSectionLinks.js';

// Every interaction on Home, in dependency order: motion preferences and
// scale first, then the hands (the axis reads their reach), then the rest.
// All are effect-only, so the prerendered markup is unaffected.
export function useHomeEffects(rt) {
  useMotionPrefs(rt);
  useScaleVar(rt);
  useRuntimeEvents(rt);
  useHandsReach(rt);
  useAxisThread(rt);
  useStatColumns(rt);
  useLantern(rt);
  useLightDownLadder(rt);
  useBeStill(rt);
  useGoldEdgeReveal(rt);
  useSectionLinks(rt);
}
