import { useEffect, useLayoutEffect } from 'react';

// useLayoutEffect on the client; plain useEffect where there is no window
// (the build-time prerender), which avoids the server-side layout-effect warning.
export const useIsoLayoutEffect = typeof window !== 'undefined' ? useLayoutEffect : useEffect;
