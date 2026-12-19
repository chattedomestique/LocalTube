import type { ToolAdvice } from '../lib/toolHealth'

/**
 * "yt-dlp looks out of date. In Terminal run: brew upgrade yt-dlp - then press
 * Try again." Parent-only: it is mounted in the Settings status card and the
 * Downloads popover, neither of which a child can reach (AC-6). Renders
 * nothing when there is no advice.
 */
export default function ToolAdviceBanner({ advice }: { advice: ToolAdvice | null }) {
  if (!advice) return null
  return (
    <div
      role="note"
      style={{
        marginTop: 8,
        padding: '8px 12px',
        borderRadius: 10,
        background: 'rgba(251,191,36,0.10)',
        border: '1px solid rgba(251,191,36,0.30)',
        color: '#fde68a',
        fontSize: 13,
        lineHeight: 1.45,
      }}
    >
      {advice.lead}
      <code style={{ fontFamily: 'ui-monospace, monospace', color: 'var(--text-primary)' }}>{advice.command}</code>
      {advice.tail}
    </div>
  )
}
