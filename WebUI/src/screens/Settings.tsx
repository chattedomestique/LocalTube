import type { ReactNode } from 'react'
import { useState, useMemo } from 'react'
import { useAppStore } from '../store'
import type { AppSettings, LibraryScanResult } from '../types'
import { formatBytes } from '../utils'
import DownloadStatusCard from '../components/DownloadStatusCard'
import { reconcileDraft } from '../lib/settingsDraft'
import { useSettledFor } from '../lib/useSettledFor'
import { useNow } from '../lib/useNow'
import { ytDlpHealth } from '../lib/toolHealth'
import {
  INSTALL_TOOLS_HINT,
  MINUTES_PER_DAY,
  formatClock,
  validateWindow,
  windowOptions,
  windowSummary,
  toneColor,
} from '../lib/downloadStatus'

/** After this long "Scanning…" gives the button back (Swift ignores a second
 *  scan while one is running, so pressing it again is harmless). */
const SCAN_STUCK_MS = 3 * 60_000

const QUALITY_OPTIONS = [
  { value: 'best',     label: 'Best Available (up to 1080p)' },
  { value: '1080p',    label: '1080p (Full HD)' },
  { value: '720p',     label: '720p (HD)' },
  { value: '480p',     label: '480p (SD)' },
  { value: '360p',     label: '360p (Low)' },
  { value: 'audio',    label: 'Audio Only' },
]

// M14 fix: Added htmlFor/id association for accessible labels.
function SettingRow({
  label,
  description,
  htmlFor,
  children,
}: {
  label: string
  description?: ReactNode
  htmlFor?: string
  children: ReactNode
}) {
  return (
    <div style={{
      display: 'flex',
      alignItems: 'center',
      justifyContent: 'space-between',
      gap: 24,
      padding: '16px 20px',
    }}>
      <div style={{ minWidth: 0 }}>
        <label
          htmlFor={htmlFor}
          style={{
            fontSize: 14,
            fontWeight: 500,
            color: 'var(--text-primary)',
            marginBottom: description ? 3 : 0,
            display: 'block',
          }}
        >
          {label}
        </label>
        {description && (
          <div style={{ fontSize: 13, color: 'var(--text-tertiary)' }}>
            {description}
          </div>
        )}
      </div>
      <div style={{ flexShrink: 0 }}>
        {children}
      </div>
    </div>
  )
}

function Divider() {
  return <div style={{ height: 1, background: 'rgba(255,255,255,0.09)', margin: '0 20px' }} />
}

const PANEL_STYLE = {
  background: 'linear-gradient(135deg, rgba(255,255,255,0.07) 0%, rgba(255,255,255,0.04) 100%)',
  backgroundColor: 'rgba(20,20,25,0.7)',
  backdropFilter: 'blur(20px) saturate(180%)',
  WebkitBackdropFilter: 'blur(20px) saturate(180%)',
  border: '0.5px solid rgba(255,255,255,0.12)',
  borderRadius: 14,
  overflow: 'hidden',
  boxShadow: '0 4px 16px rgba(0,0,0,0.35), 0 1px 4px rgba(0,0,0,0.2), inset 0 0 0 1px rgba(255,255,255,0.06)',
} as const

// Only these keys are user-editable here. The download folder is changed
// through the relocation flow (Change… button), never by "Save".
type EditableSettings = Pick<
  AppSettings,
  | 'downloadQuality' | 'checkDepsOnLaunch' | 'editorAutoLockMinutes'
  | 'downloadScheduleEnabled' | 'downloadWindowStartMinute' | 'downloadWindowEndMinute'
  | 'keepAwakeWhileQueued' | 'minFreeDiskGB'
>
// Defaults mirror Swift's AppSettings (PLAN §3.4) for blobs that predate them.
const DEFAULT_WINDOW_START = 1380
const DEFAULT_WINDOW_END = 240
const DEFAULT_MIN_FREE_GB = 5
function pickEditable(s: AppSettings): EditableSettings {
  return {
    downloadQuality: s.downloadQuality ?? 'best',
    checkDepsOnLaunch: s.checkDepsOnLaunch ?? true,
    editorAutoLockMinutes: s.editorAutoLockMinutes ?? 10,
    downloadScheduleEnabled: s.downloadScheduleEnabled ?? true,
    downloadWindowStartMinute: s.downloadWindowStartMinute ?? DEFAULT_WINDOW_START,
    downloadWindowEndMinute: s.downloadWindowEndMinute ?? DEFAULT_WINDOW_END,
    keepAwakeWhileQueued: s.keepAwakeWhileQueued ?? true,
    minFreeDiskGB: s.minFreeDiskGB ?? DEFAULT_MIN_FREE_GB,
  }
}

/** The 30-minute grid, plus the stored value itself if it is off-grid (a
 *  hand-edited or older setting) so the <select> can always show it. */
function timeOptions(current: number) {
  const base = windowOptions()
  if (current % 30 === 0 || current < 0 || current >= MINUTES_PER_DAY) return base
  return [...base, { value: current, label: formatClock(current) }].sort((a, b) => a.value - b.value)
}

export default function Settings() {
  const { state, send } = useAppStore()
  const { settings, dependencyStatus, lastScan, isScanning, videos, appVersion } = state
  const [local, setLocal] = useState<EditableSettings>(() => pickEditable(settings))
  // JSON of the saved values `local` was last seeded from.
  const savedKey = JSON.stringify(pickEditable(settings))
  const [seededKey, setSeededKey] = useState(savedKey)
  const [saved, setSaved] = useState(false)
  const [checkingDeps, setCheckingDeps] = useState(false)
  const [showAdvanced, setShowAdvanced] = useState(false)
  // A scan that never reports back must not leave the button dead for good.
  const scanStuck = useSettledFor(!!isScanning, SCAN_STUCK_MS)
  const scanning = !!isScanning && !scanStuck
  // Raw text of the free-space field while it is being typed; null = show
  // the committed number.
  const [diskDraft, setDiskDraft] = useState<string | null>(null)
  // yt-dlp's age is worded against "now"; one shared minute ticker.
  const now = useNow()
  const ytHealth = ytDlpHealth(dependencyStatus.ytDlpVersion, now)

  // Swift re-sends the whole state on every channel sync, banner fetch and
  // window open, and each snapshot carries a new `settings` object. Only a
  // real change of the saved values may touch the form, and never while the
  // parent has unsaved edits (WU-1).
  if (savedKey !== seededKey) {
    setSeededKey(savedKey)
    if (reconcileDraft(seededKey, savedKey, JSON.stringify(local)) === 'adopt') {
      setLocal(pickEditable(settings))
      setDiskDraft(null)
    }
  }

  const handleSave = () => {
    if (saveBlocked) return
    send({ type: 'saveSettings', payload: { ...settings, ...local } })
    setSaved(true)
    setTimeout(() => setSaved(false), 2000)
  }

  const handleChangePath = () => {
    send({ type: 'chooseLibraryFolder' })
  }

  const handleCheckDeps = () => {
    setCheckingDeps(true)
    send({ type: 'checkDependencies' })
    setTimeout(() => setCheckingDeps(false), 3000)
  }

  const hasChanges = JSON.stringify(local) !== JSON.stringify(pickEditable(settings))

  // Download window validation (R2). Equal times can never be saved: Swift
  // would discard both values and toast.
  const windowStart = local.downloadWindowStartMinute ?? DEFAULT_WINDOW_START
  const windowEnd = local.downloadWindowEndMinute ?? DEFAULT_WINDOW_END
  const scheduleOn = local.downloadScheduleEnabled ?? true
  const windowCheck = validateWindow(windowStart, windowEnd)
  const diskDraftValue = diskDraft === null ? null : Number(diskDraft)
  const diskInvalid = diskDraftValue !== null
    && !(Number.isInteger(diskDraftValue) && diskDraftValue >= 1 && diskDraftValue <= 500)
  const saveBlocked = windowCheck?.level === 'error' || diskInvalid
  const revert = () => {
    setLocal(pickEditable(settings))
    setDiskDraft(null)
  }

  const counts = useMemo(() => {
    let total = 0, ready = 0, failed = 0, pending = 0
    for (const list of Object.values(videos)) {
      for (const v of list) {
        total++
        if (v.downloadState === 'ready') ready++
        else if (v.downloadState === 'error') failed++
        else pending++
      }
    }
    return { total, ready, failed, pending }
  }, [videos])

  const folderPath = settings.downloadFolderPath ?? ''
  const folderName = folderPath.split('/').filter(Boolean).pop() ?? folderPath

  return (
    <div className="screen-enter" style={{
      display: 'flex',
      flexDirection: 'column',
      height: '100%',
      background: 'var(--bg)',
    }}>
      {/* Top bar provided by EditorShell — Settings just renders content. */}

      {/* Content */}
      <div style={{
        flex: 1,
        overflowY: 'auto',
        padding: '24px',
        display: 'flex',
        flexDirection: 'column',
        gap: 20,
        maxWidth: 640,
        width: '100%',
        margin: '0 auto',
      }}>
        {/* Library section */}
        <div>
          <p className="lt-label" style={{ marginBottom: 10 }}>Library</p>
          <div style={PANEL_STYLE}>
            <SettingRow
              label="Library Folder"
              description={
                <span
                  title={folderPath}
                  style={{
                    fontFamily: 'ui-monospace, monospace',
                    display: 'block',
                    maxWidth: 360,
                    overflow: 'hidden',
                    textOverflow: 'ellipsis',
                    whiteSpace: 'nowrap',
                  }}
                >
                  {folderPath || 'Not set'}
                </span>
              }
            >
              <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                {folderPath && (
                  <button
                    className="lt-btn-ghost"
                    onClick={() => send({ type: 'revealLibraryFolder' })}
                    style={{ padding: '6px 10px', fontSize: 12 }}
                    title={`Reveal ${folderName} in Finder`}
                  >
                    Show in Finder
                  </button>
                )}
                <button
                  className="lt-btn-secondary"
                  onClick={handleChangePath}
                  style={{ padding: '6px 12px', fontSize: 12 }}
                  title="Move the library, adopt a folder you moved by hand, or just change where new downloads go"
                >
                  Change…
                </button>
              </div>
            </SettingRow>

            <Divider />

            <SettingRow
              label="Verify Library"
              description={
                <>
                  {counts.ready} of {counts.total} videos downloaded
                  {counts.pending > 0 && ` · ${counts.pending} pending`}
                  {counts.failed > 0 && ` · ${counts.failed} failed`}
                  <br />
                  Checks every video file is where the library expects it, repairs
                  paths after a move, and re-queues anything that's gone missing.
                </>
              }
            >
              <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                {counts.failed > 0 && (
                  <button
                    className="lt-btn-secondary"
                    onClick={() => send({ type: 'retryFailedDownloads', payload: {} })}
                    style={{ padding: '6px 12px', fontSize: 12 }}
                  >
                    Retry {counts.failed} failed
                  </button>
                )}
                <button
                  className="lt-btn-secondary"
                  onClick={() => send({ type: 'verifyLibrary' })}
                  disabled={scanning}
                  style={{ padding: '6px 12px', fontSize: 12 }}
                >
                  {scanning ? (
                    <>
                      <svg className="spinner" width="13" height="13" viewBox="0 0 13 13" fill="none">
                        <circle cx="6.5" cy="6.5" r="5" stroke="rgba(255,255,255,0.2)" strokeWidth="1.5" />
                        <path d="M6.5 1.5A5 5 0 0 1 11.5 6.5" stroke="var(--text-secondary)" strokeWidth="1.5" strokeLinecap="round" />
                      </svg>
                      Scanning…
                    </>
                  ) : 'Verify Now'}
                </button>
              </div>
            </SettingRow>

            {lastScan && (
              <>
                <Divider />
                <ScanSummary scan={lastScan} />
              </>
            )}
          </div>
        </div>

        {/* Downloads section */}
        <div>
          <p className="lt-label" style={{ marginBottom: 10 }}>Downloads</p>
          <div style={PANEL_STYLE}>
            {/* Live status — reflects the saved schedule, not the edits below. */}
            <DownloadStatusCard />

            <Divider />

            <SettingRow
              label="Only download during set hours"
              description={scheduleOn
                ? 'Videos download only inside the window below, so playback stays smooth the rest of the day.'
                : 'Downloads can run at any time, except while a video is playing.'}
              htmlFor="setting-schedule"
            >
              <input
                id="setting-schedule"
                type="checkbox"
                checked={scheduleOn}
                onChange={e => setLocal(prev => ({ ...prev, downloadScheduleEnabled: e.target.checked }))}
                style={{ width: 20, height: 20, accentColor: 'var(--accent)' }}
              />
            </SettingRow>

            <Divider />

            <div aria-disabled={!scheduleOn} style={{ opacity: scheduleOn ? 1 : 0.5 }}>
              <SettingRow
                label="Download window"
                description={windowCheck?.level === 'error'
                  ? 'Choose two different times'
                  : windowSummary(windowStart, windowEnd)}
              >
                <div role="group" aria-label="Download window" style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                  <select
                    className="lt-input"
                    aria-label="Window start"
                    value={windowStart}
                    disabled={!scheduleOn}
                    onChange={e => setLocal(prev => ({ ...prev, downloadWindowStartMinute: Number(e.target.value) }))}
                    style={{ width: 128, padding: '7px 28px 7px 12px' }}
                  >
                    {timeOptions(windowStart).map(o => (
                      <option key={o.value} value={o.value}>{o.label}</option>
                    ))}
                  </select>
                  <span aria-hidden style={{ fontSize: 13, color: 'var(--text-secondary)' }}>to</span>
                  <select
                    className="lt-input"
                    aria-label="Window end"
                    value={windowEnd}
                    disabled={!scheduleOn}
                    onChange={e => setLocal(prev => ({ ...prev, downloadWindowEndMinute: Number(e.target.value) }))}
                    style={{ width: 128, padding: '7px 28px 7px 12px' }}
                  >
                    {timeOptions(windowEnd).map(o => (
                      <option key={o.value} value={o.value}>{o.label}</option>
                    ))}
                  </select>
                </div>
              </SettingRow>
              <div style={{ padding: '0 20px 14px', marginTop: -6 }}>
                <div style={{ fontSize: 13, color: 'var(--text-secondary)', lineHeight: 1.45 }}>
                  Your Mac needs to be awake and LocalTube open during this time.
                </div>
              </div>
            </div>
            {windowCheck && (
              <div
                role={windowCheck.level === 'error' ? 'alert' : 'status'}
                style={{
                  margin: '0 20px 14px',
                  fontSize: 13,
                  lineHeight: 1.45,
                  color: windowCheck.level === 'error'
                    ? 'var(--destructive)'
                    : windowCheck.level === 'warning' ? toneColor('amber') : 'var(--blue)',
                }}
              >
                {windowCheck.message}
              </div>
            )}

            <Divider />

            <SettingRow
              label="Keep this Mac awake while videos are waiting"
              htmlFor="setting-keepawake"
            >
              <input
                id="setting-keepawake"
                type="checkbox"
                checked={local.keepAwakeWhileQueued ?? true}
                onChange={e => setLocal(prev => ({ ...prev, keepAwakeWhileQueued: e.target.checked }))}
                style={{ width: 20, height: 20, accentColor: 'var(--accent)' }}
              />
            </SettingRow>
            <div style={{ padding: '0 20px 16px', marginTop: -6, fontSize: 13, color: 'var(--text-tertiary)', lineHeight: 1.45 }}>
              Downloads never run while a video is playing. A sleeping Mac cannot download — leave it
              plugged in; LocalTube keeps it awake while videos are waiting.
            </div>

            <Divider />

            <SettingRow
              label="Download Quality"
              description="Quality for new downloads. H.264 is preferred so videos play smoothly."
              htmlFor="setting-quality"
            >
              <select
                id="setting-quality"
                className="lt-input"
                value={local.downloadQuality}
                onChange={e => setLocal(prev => ({ ...prev, downloadQuality: e.target.value }))}
                style={{ width: 220, padding: '7px 32px 7px 12px' }}
              >
                {QUALITY_OPTIONS.map(opt => (
                  <option key={opt.value} value={opt.value}>{opt.label}</option>
                ))}
              </select>
            </SettingRow>

            <Divider />

            <SettingRow
              label="Check tools on launch"
              description="Verify yt-dlp and ffmpeg are installed every time LocalTube starts"
              htmlFor="setting-checkdeps"
            >
              <input
                id="setting-checkdeps"
                type="checkbox"
                checked={local.checkDepsOnLaunch ?? true}
                onChange={e => setLocal(prev => ({ ...prev, checkDepsOnLaunch: e.target.checked }))}
                style={{ width: 18, height: 18, accentColor: 'var(--accent)' }}
              />
            </SettingRow>

            <Divider />

            {/* Advanced — rarely needed */}
            <div style={{ padding: '10px 20px' }}>
              <button
                type="button"
                onClick={() => setShowAdvanced(v => !v)}
                aria-expanded={showAdvanced}
                aria-controls="download-advanced"
                style={{
                  display: 'flex',
                  alignItems: 'center',
                  gap: 6,
                  background: 'none',
                  border: 'none',
                  padding: '4px 0',
                  color: 'var(--text-secondary)',
                  fontSize: 13,
                  fontWeight: 600,
                  cursor: 'pointer',
                }}
              >
                <svg
                  width="10" height="10" viewBox="0 0 10 10" fill="none" aria-hidden
                  style={{ transform: showAdvanced ? 'rotate(90deg)' : 'none', transition: 'transform 140ms ease' }}
                >
                  <path d="M3 1.5L7 5L3 8.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
                </svg>
                Advanced
              </button>
            </div>
            {showAdvanced && (
              <div id="download-advanced">
                <SettingRow
                  label="Stop downloading when free space is below"
                  description={
                    diskInvalid
                      ? <span role="alert" style={{ color: 'var(--destructive)' }}>Enter a whole number from 1 to 500.</span>
                      : 'Downloads pause on their own and resume when there is room again.'
                  }
                  htmlFor="setting-mindisk"
                >
                  <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                    <input
                      id="setting-mindisk"
                      className="lt-input"
                      type="number"
                      inputMode="numeric"
                      min={1}
                      max={500}
                      step={1}
                      value={diskDraft ?? String(local.minFreeDiskGB ?? DEFAULT_MIN_FREE_GB)}
                      aria-invalid={diskInvalid}
                      onChange={e => {
                        const raw = e.target.value
                        setDiskDraft(raw)
                        const n = Number(raw)
                        if (raw.trim() !== '' && Number.isInteger(n) && n >= 1 && n <= 500) {
                          setLocal(prev => ({ ...prev, minFreeDiskGB: n }))
                        }
                      }}
                      onBlur={() => setDiskDraft(null)}
                      style={{ width: 84, padding: '7px 10px' }}
                    />
                    <span style={{ fontSize: 13, color: 'var(--text-secondary)' }}>GB</span>
                  </div>
                </SettingRow>
              </div>
            )}
          </div>
        </div>


        {/* Dependencies section */}
        <div>
          <p className="lt-label" style={{ marginBottom: 10 }}>Dependencies</p>
          <div style={PANEL_STYLE}>
            <SettingRow
              label="yt-dlp"
              description={
                <>
                  YouTube download engine
                  {dependencyStatus.ytDlp && ytHealth.version && (
                    <span style={{ display: 'block', marginTop: 2 }}>Version {ytHealth.version}</span>
                  )}
                  {dependencyStatus.ytDlp && ytHealth.warning && (
                    <span style={{ display: 'block', marginTop: 4, color: toneColor('amber') }}>
                      {ytHealth.warning}. In Terminal run: <code style={{ fontFamily: 'ui-monospace, monospace' }}>brew upgrade yt-dlp</code>
                    </span>
                  )}
                </>
              }
            >
              <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                <DepStatus ok={dependencyStatus.ytDlp} />
              </div>
            </SettingRow>

            <Divider />

            <SettingRow
              label="ffmpeg"
              description="Audio/video processing"
            >
              <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                <DepStatus ok={dependencyStatus.ffmpeg} />
              </div>
            </SettingRow>

            <Divider />

            {(!dependencyStatus.ytDlp || !dependencyStatus.ffmpeg) && (
              <div style={{ padding: '12px 20px 0', fontSize: 13, color: toneColor('amber'), lineHeight: 1.45 }}>
                {INSTALL_TOOLS_HINT}
              </div>
            )}

            <div style={{ padding: '12px 20px' }}>
              <button
                className="lt-btn-secondary"
                onClick={handleCheckDeps}
                disabled={checkingDeps}
                style={{ fontSize: 13 }}
              >
                {checkingDeps ? (
                  <>
                    <svg className="spinner" width="13" height="13" viewBox="0 0 13 13" fill="none">
                      <circle cx="6.5" cy="6.5" r="5" stroke="rgba(255,255,255,0.2)" strokeWidth="1.5" />
                      <path d="M6.5 1.5A5 5 0 0 1 11.5 6.5" stroke="var(--text-secondary)" strokeWidth="1.5" strokeLinecap="round" />
                    </svg>
                    Checking...
                  </>
                ) : (
                  <>
                    <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                      <path d="M11 6.5A4.5 4.5 0 1 1 6.5 2M11 2v3H8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
                    </svg>
                    Check Dependencies
                  </>
                )}
              </button>
            </div>
          </div>
        </div>

        {/* About */}
        <div>
          <p className="lt-label" style={{ marginBottom: 10 }}>About</p>
          <div style={PANEL_STYLE}>
            <SettingRow label="LocalTube" description="Your offline YouTube library">
              <span style={{ fontSize: 12, color: 'var(--text-tertiary)', fontFamily: 'ui-monospace, monospace' }}>
                v{appVersion ?? '—'}
              </span>
            </SettingRow>
            <Divider />
            <SettingRow
              label="Software Update"
              description="LocalTube checks for new versions automatically once a day and installs them with your OK."
            >
              <button
                className="lt-btn-secondary"
                onClick={() => send({ type: 'checkForUpdates' })}
                style={{ padding: '6px 12px', fontSize: 12 }}
              >
                Check for Updates…
              </button>
            </SettingRow>
            <Divider />
            <SettingRow
              label="Backups"
              description="A database snapshot is taken before every upgrade and folder move, in Application Support → LocalTube → backups."
            >
              <span />
            </SettingRow>
          </div>
        </div>
      </div>

      {/* Save bar */}
      {(hasChanges || saved) && (
        <div style={{
          padding: '12px 24px',
          background: 'linear-gradient(135deg, rgba(255,255,255,0.09) 0%, rgba(255,255,255,0.06) 100%)',
          backgroundColor: 'rgba(13,13,15,0.85)',
          backdropFilter: 'blur(24px) saturate(180%)',
          WebkitBackdropFilter: 'blur(24px) saturate(180%)',
          borderTop: '0.5px solid rgba(255,255,255,0.1)',
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'space-between',
          flexShrink: 0,
        }}>
          <span style={{ fontSize: 13, color: 'var(--text-secondary)' }}>
            {saved ? '✓ Settings saved' : 'You have unsaved changes'}
          </span>
          <div style={{ display: 'flex', gap: 8 }}>
            {!saved && (
              <button
                className="lt-btn-ghost"
                onClick={revert}
                style={{ fontSize: 13 }}
              >
                Revert
              </button>
            )}
            <button
              className="lt-btn-primary"
              onClick={handleSave}
              disabled={saveBlocked}
              title={saveBlocked ? 'Fix the highlighted setting to save' : undefined}
              style={{
                fontSize: 13,
                padding: '8px 16px',
                ...(saveBlocked ? { opacity: 0.5, cursor: 'not-allowed' } : null),
              }}
            >
              {saved ? (
                <>
                  <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                    <path d="M2 6.5L5.5 10L11 3" stroke="white" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
                  </svg>
                  Saved
                </>
              ) : 'Save Settings'}
            </button>
          </div>
        </div>
      )}
    </div>
  )
}

function ScanSummary({ scan }: { scan: LibraryScanResult }) {
  const when = scan.scannedAt ? new Date(scan.scannedAt) : null
  const problems = scan.missingFiles + scan.partialFiles + scan.orphanFiles + scan.errors.length
  const items: { label: string; value: string; tone?: 'ok' | 'warn' | 'bad' }[] = [
    { label: 'Downloaded', value: `${scan.readyVideos} / ${scan.totalVideos}` },
    { label: 'Paths repaired', value: String(scan.healedPaths + scan.bannersHealed), tone: scan.healedPaths + scan.bannersHealed > 0 ? 'ok' : undefined },
    { label: 'Missing files', value: scan.requeued > 0 ? `${scan.missingFiles} (${scan.requeued} re-queued)` : String(scan.missingFiles), tone: scan.missingFiles > 0 ? 'warn' : undefined },
    { label: 'Thumbnails rebuilt', value: String(scan.thumbnailsQueuedForRegeneration) },
    { label: 'Leftover partial files', value: String(scan.partialFiles), tone: scan.partialFiles > 0 ? 'warn' : undefined },
    { label: 'Unreferenced files', value: scan.orphanFiles > 0 ? `${scan.orphanFiles} (${formatBytes(scan.orphanBytes)})` : '0', tone: scan.orphanFiles > 0 ? 'warn' : undefined },
  ]
  return (
    <div style={{ padding: '14px 20px 16px' }}>
      <div style={{ display: 'flex', alignItems: 'baseline', justifyContent: 'space-between', marginBottom: 10 }}>
        <span style={{ fontSize: 13, fontWeight: 600, color: problems > 0 ? '#fde68a' : 'var(--success)' }}>
          {!scan.folderAvailable
            ? 'Library folder was not reachable'
            : problems > 0 ? 'Last scan found things to look at' : 'Last scan: everything in place'}
        </span>
        {when && (
          <span style={{ fontSize: 11, color: 'var(--text-tertiary)' }}>{when.toLocaleString()}</span>
        )}
      </div>
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3, minmax(0, 1fr))', gap: '8px 16px' }}>
        {items.map(it => (
          <div key={it.label}>
            <div style={{ fontSize: 11, color: 'var(--text-tertiary)', textTransform: 'uppercase', letterSpacing: '0.04em' }}>{it.label}</div>
            <div style={{
              fontSize: 14,
              fontWeight: 600,
              color: it.tone === 'bad' ? '#fca5a5' : it.tone === 'warn' ? '#fde68a' : it.tone === 'ok' ? 'var(--success)' : 'var(--text-primary)',
            }}>
              {it.value}
            </div>
          </div>
        ))}
      </div>
      {scan.errors.length > 0 && (
        <ul style={{ margin: '10px 0 0', paddingLeft: 18, fontSize: 12, color: '#fca5a5' }}>
          {scan.errors.map((e, i) => <li key={i}>{e}</li>)}
        </ul>
      )}
    </div>
  )
}

function DepStatus({ ok }: { ok: boolean }) {
  return (
    <div style={{
      display: 'flex',
      alignItems: 'center',
      gap: 6,
      padding: '4px 10px',
      borderRadius: 8,
      background: ok ? 'rgba(52,211,153,0.1)' : 'rgba(248,113,113,0.1)',
      border: `1px solid ${ok ? 'rgba(52,211,153,0.3)' : 'rgba(248,113,113,0.3)'}`,
    }}>
      <div style={{
        width: 7,
        height: 7,
        borderRadius: '50%',
        background: ok ? 'var(--success)' : 'var(--destructive)',
        boxShadow: `0 0 6px ${ok ? 'rgba(52,211,153,0.6)' : 'rgba(248,113,113,0.6)'}`,
      }} />
      <span style={{
        fontSize: 12,
        fontWeight: 600,
        color: ok ? 'var(--success)' : 'var(--destructive)',
      }}>
        {ok ? 'Installed' : 'Missing'}
      </span>
    </div>
  )
}
