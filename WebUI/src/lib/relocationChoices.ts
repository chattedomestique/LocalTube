// Which of the three "Change library folder" choices the sheet offers, and
// which of them can be pressed. Pure so the rules are tested without React:
//
//  - Move is a parent's choice and needs the current folder to be reachable
//    (nothing can be moved out of an unplugged drive) and room to hold it.
//  - "Only save new downloads here" re-points the library: a parent's choice.
//  - "Use files already in this folder" is the safe recovery and the only one
//    a session without admin rights may use (Swift refuses the other two).

import type { LibraryFolderAnalysis } from '../types'

type Analysis = Pick<
  LibraryFolderAnalysis,
  'canMove' | 'canAdopt' | 'writable' | 'freeBytes' | 'libraryBytes' | 'currentRootReachable'
>

export interface RelocationChoice {
  shown: boolean
  enabled: boolean
}

export interface RelocationChoices {
  move: RelocationChoice
  adopt: RelocationChoice
  switchOnly: RelocationChoice
  /** The current library folder cannot be reached (absent = reachable). */
  currentUnreachable: boolean
  /** Enough free space in the new folder to move the whole library. */
  spaceOk: boolean
}

export function relocationChoices(analysis: Analysis, admin: boolean): RelocationChoices {
  const currentUnreachable = analysis.currentRootReachable === false
  const spaceOk = analysis.freeBytes === 0 || analysis.libraryBytes === 0 || analysis.freeBytes >= analysis.libraryBytes
  return {
    move: { shown: admin, enabled: admin && analysis.canMove && spaceOk && !currentUnreachable },
    adopt: { shown: true, enabled: analysis.canAdopt },
    switchOnly: { shown: admin, enabled: admin && analysis.writable },
    currentUnreachable,
    spaceOk,
  }
}
