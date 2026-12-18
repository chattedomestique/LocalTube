// Settings keeps an unsaved copy of the form (`local`). Swift re-sends the
// whole state on every channel sync, banner fetch and window open, so the
// saved settings arrive again and again, usually unchanged. This decides
// what to do with the draft when they do (WU-1). Pure and string-based so it
// can be tested without React.

/**
 * `prevSaved` / `nextSaved` / `local` are the JSON of the editable settings:
 * the saved values the draft was last seeded from, the saved values now, and
 * the draft.
 *
 *  - 'adopt': the saved values changed and the parent has not edited the
 *    form, so show the new saved values.
 *  - 'keep': nothing changed, or the parent has unsaved edits that must
 *    never be thrown away by an unrelated update.
 */
export function reconcileDraft(prevSaved: string, nextSaved: string, local: string): 'adopt' | 'keep' {
  if (nextSaved === prevSaved) return 'keep'
  return local === prevSaved ? 'adopt' : 'keep'
}
