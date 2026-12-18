import { useState, useRef, useCallback, useEffect, useId } from 'react'
import { useAppStore } from '../store'
import { useEscapeKey } from '../lib/useEscapeKey'
import FocusScope from '../components/FocusScope'

export default function PINEntry() {
  const { send, setOnPINValidated, setPostPinNav } = useAppStore()
  const [pin, setPin] = useState('')
  const [shaking, setShaking] = useState(false)
  const [error, setError] = useState(false)
  const [lockoutSeconds, setLockoutSeconds] = useState(0)
  const [focusedIdx, setFocusedIdx] = useState(-1)
  const inputRef = useRef<HTMLInputElement>(null)
  const titleId = useId()

  // Count the lockout down locally so the message stays accurate without
  // another round-trip to Swift.
  useEffect(() => {
    if (lockoutSeconds <= 0) return
    const id = window.setInterval(() => {
      setLockoutSeconds(s => (s <= 1 ? 0 : s - 1))
    }, 1000)
    return () => window.clearInterval(id)
  }, [lockoutSeconds])

  const digits = pin.split('').concat(Array(4).fill('')).slice(0, 4)
  const cursorIdx = Math.min(pin.length, 3)

  // Auto-focus on mount
  useEffect(() => {
    setTimeout(() => inputRef.current?.focus(), 100)
  }, [])

  useEffect(() => {
    setOnPINValidated((valid: boolean, lockout: number) => {
      if (!valid) {
        setShaking(true)
        setError(true)
        setLockoutSeconds(lockout)
        setPin('')
        setTimeout(() => setShaking(false), 600)
      }
    })
    return () => setOnPINValidated(undefined)
  }, [setOnPINValidated])

  // C5 fix: Auto-submit when 4 digits are entered, then immediately
  // clear the PIN from component state to minimize exposure. The submit
  // happens straight from the input handler (no effect → no double-send
  // under StrictMode, which would burn two PIN attempts per entry).
  const commitPin = useCallback((next: string) => {
    if (next.length >= 4) {
      setPin('')
      send({ type: 'validatePIN', payload: { pin: next.slice(0, 4) } })
    } else {
      setPin(next)
    }
  }, [send])

  const handleKeyDown = useCallback(
    (e: React.KeyboardEvent<HTMLInputElement>) => {
      if (e.key === 'Backspace') {
        commitPin(pin.slice(0, -1))
        setError(false)
      }
    },
    [commitPin, pin]
  )

  const handleInput = useCallback(
    (e: React.ChangeEvent<HTMLInputElement>) => {
      const raw = e.target.value.replace(/\D/g, '')
      e.target.value = ''
      setError(false)
      if (lockoutSeconds > 0) return   // refused until the lockout expires
      commitPin(pin + raw)
    },
    [commitPin, pin, lockoutSeconds]
  )

  const handleCancel = () => {
    // dismissPINEntry only closes the modal — doesn't mutate appMode like
    // exitEditorMode does (which was the bug: exitEditorMode emits only
    // appModeChanged, which doesn't carry showPINEntry, so the modal
    // stayed up).
    send({ type: 'dismissPINEntry' })
    setPostPinNav(undefined) // the parent backed out: forget where they were headed
  }

  // Escape is the same as Cancel.
  useEscapeKey(handleCancel)

  return (
    <FocusScope>
      <div className="modal-backdrop" role="presentation" style={{ zIndex: 200 }}>
        <div
          className={`modal-panel ${shaking ? 'shake' : ''}`}
          role="dialog"
          aria-modal="true"
          aria-labelledby={titleId}
          style={{
            width: 360,
            padding: '40px 36px',
            display: 'flex',
            flexDirection: 'column',
            alignItems: 'center',
            gap: 28,
          }}
        >
          {/* Icon */}
          <div style={{
            width: 60,
            height: 60,
            borderRadius: 18,
            background: 'var(--accent-dim)',
            border: '1px solid rgba(155,93,229,0.3)',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
          }}>
            <svg width="28" height="28" viewBox="0 0 28 28" fill="none">
              <rect x="5" y="13" width="18" height="12" rx="2.5" fill="var(--accent)" opacity="0.9" />
              <path d="M9 13V10C9 7.24 11.24 5 14 5C16.76 5 19 7.24 19 10V13" stroke="var(--accent)" strokeWidth="2" strokeLinecap="round" fill="none" />
              <circle cx="14" cy="19" r="2" fill="white" />
            </svg>
          </div>

          {/* Title */}
          <div style={{ textAlign: 'center', marginTop: -8 }}>
            <h2 id={titleId} style={{ fontSize: 20, marginBottom: 6 }}>Enter Admin PIN</h2>
            <p style={{ fontSize: 13, color: 'var(--text-secondary)' }}>
              Enter your 4-digit PIN to unlock admin mode.
            </p>
          </div>

          {/* PIN digits */}
          <div style={{ position: 'relative', width: '100%' }}>
            <div style={{
              display: 'flex',
              gap: 12,
              justifyContent: 'center',
            }}>
              {digits.map((d, i) => (
                <div
                  key={i}
                  onClick={() => inputRef.current?.focus()}
                  style={{
                    width: 56,
                    height: 64,
                    border: '2px solid',
                    borderColor: error
                      ? 'rgba(248,113,113,0.6)'
                      : focusedIdx >= 0 && i === cursorIdx
                        ? 'var(--accent)'
                        : d
                          ? 'var(--border-strong)'
                          : 'var(--border)',
                    borderRadius: 12,
                    background: error ? 'rgba(248,113,113,0.05)' : 'var(--surface-el)',
                    display: 'flex',
                    alignItems: 'center',
                    justifyContent: 'center',
                    fontSize: 28,
                    fontWeight: 700,
                    color: error ? 'var(--destructive)' : 'var(--text-primary)',
                    boxShadow: focusedIdx >= 0 && i === cursorIdx && !error
                      ? '0 0 0 3px var(--accent-dim)'
                      : 'none',
                    transition: 'all 0.15s ease',
                    cursor: 'text',
                  }}
                >
                  {d ? '●' : (
                    focusedIdx >= 0 && i === cursorIdx ? (
                      <div style={{
                        width: 2,
                        height: 28,
                        background: 'var(--accent)',
                        borderRadius: 1,
                        animation: 'pulse-glow 1s ease-in-out infinite',
                      }} />
                    ) : null
                  )}
                </div>
              ))}
            </div>

            {/* Hidden input */}
            <input
              ref={inputRef}
              aria-label="PIN digits"
              autoComplete="off"
              type="text"
              inputMode="numeric"
              pattern="[0-9]*"
              style={{
                position: 'absolute',
                opacity: 0,
                width: '100%',
                height: '100%',
                top: 0,
                left: 0,
                cursor: 'text',
              }}
              onFocus={() => setFocusedIdx(cursorIdx)}
              onBlur={() => setFocusedIdx(-1)}
              onKeyDown={handleKeyDown}
              onChange={handleInput}
            />
          </div>

          {/* Error message */}
          {error && (
            <div style={{
              display: 'flex',
              alignItems: 'center',
              gap: 6,
              marginTop: -12,
              padding: '8px 14px',
              background: 'rgba(248,113,113,0.1)',
              border: '1px solid rgba(248,113,113,0.25)',
              borderRadius: 8,
            }}>
              <svg width="14" height="14" viewBox="0 0 14 14" fill="none">
                <circle cx="7" cy="7" r="6" fill="none" stroke="#f87171" strokeWidth="1.5" />
                <path d="M7 4V7.5" stroke="#f87171" strokeWidth="1.5" strokeLinecap="round" />
                <circle cx="7" cy="10" r="0.75" fill="#f87171" />
              </svg>
              <span style={{ fontSize: 13, color: 'var(--destructive)' }}>
                {lockoutSeconds > 0
                  ? `Too many attempts — try again in ${lockoutSeconds}s`
                  : 'Incorrect PIN — please try again'}
              </span>
            </div>
          )}

          {/* Cancel */}
          <button
            className="lt-btn-ghost"
            onClick={handleCancel}
            style={{
              width: '100%',
              justifyContent: 'center',
              color: 'var(--text-secondary)',
            }}
          >
            Cancel
          </button>
        </div>
      </div>
    </FocusScope>
  )
}
