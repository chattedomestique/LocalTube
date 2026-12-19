// Timing rules for the "Change library folder" sheet. Swift answers every
// relocation request, but the sheet must still never be stuck on a spinner
// if that answer is lost, and must never claim a long move has failed.
// Pure so the rules can be tested without React.

import type { LibraryRelocationMode } from '../types'

/** No word from Swift for this long: offer a way to close the sheet. */
export const QUIET_MS = 20_000
/** switch / adopt normally finish in seconds. */
export const GIVE_UP_MS = 45_000

/**
 * How long to wait with no news before the sheet stops showing a spinner and
 * returns to its options; null = never. A move reports progress and can run
 * for a long time, and while Swift reports `isRelocating` the work is known
 * to be going on, so neither is ever abandoned automatically (the sheet can
 * still be closed once it is quiet).
 */
export function giveUpAfter(mode: LibraryRelocationMode, swiftSaysRelocating: boolean): number | null {
  if (mode === 'move' || swiftSaysRelocating) return null
  return GIVE_UP_MS
}
