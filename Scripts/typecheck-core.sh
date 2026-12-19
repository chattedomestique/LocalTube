#!/usr/bin/env bash
#
# Compile-checks (and optionally unit-tests) LocalTube's Foundation-only
# "core" on Linux — models, database, download pipeline, state — without a
# Mac. AppKit/SwiftUI/AVFoundation/WebKit/Sparkle files are excluded; the two
# core files that need Apple-only frameworks (AppLogger → os.log,
# ThumbnailService → AppKit) are swapped for shims in Scripts/linux-shims/.
#
#   Scripts/typecheck-core.sh            # type-check only
#   Scripts/typecheck-core.sh --test     # also build + run Scripts/linux-tests/*.swift
#   Scripts/typecheck-core.sh --list     # show which files are in / out
#
# LT_REQUIRE_REAL_PROCESS=1 (set by CI): a test that prints "  skipped: ..."
# because ffmpeg / ffprobe / bash is missing fails the run instead of passing
# vacuously. Unset (a normal local run), skips are only reported.
#
# Needs a Swift 6 toolchain (SWIFT_BIN=/path/to/usr/bin, default /opt/swift/usr/bin)
# and libsqlite3-dev. Language mode matches Package.swift (.v5).
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="${SWIFT_BIN:-/opt/swift/usr/bin}:$PATH"
command -v swiftc >/dev/null || { echo "swiftc not found — set SWIFT_BIN" >&2; exit 2; }

PLATFORM_RE='^import (AppKit|SwiftUI|AVFoundation|AVKit|WebKit|Sparkle|CoreMedia|UniformTypeIdentifiers|Cocoa|Security|CryptoKit|CommonCrypto|IOKit|Combine|os(\.log)?)\b'
SHIMMED='Utilities/AppLogger.swift|Services/ThumbnailService.swift'

# Real-process tests announce a scenario they could not run with a line that
# starts with "skipped:" (see skipScenario in TestSupport.swift). Counted from
# the captured output so tests that still print it themselves are covered too.
count_skips() { grep -cE '^[[:space:]]*skipped:' "$1" || true; }

# Exit status for a finished run's output file: 0, or 1 when skips are not
# allowed (LT_REQUIRE_REAL_PROCESS=1). Prints the verdict either way.
skip_verdict() {
  local n; n="$(count_skips "$1")"
  if [[ "$n" -gt 0 ]]; then
    if [[ "${LT_REQUIRE_REAL_PROCESS:-}" == "1" ]]; then
      echo "FAIL: $n real-process test scenario(s) were skipped but LT_REQUIRE_REAL_PROCESS=1 (is ffmpeg/ffprobe/bash installed?)" >&2
      return 1
    fi
    echo "note: $n real-process test scenario(s) were skipped (set LT_REQUIRE_REAL_PROCESS=1 to make that an error)"
  fi
  return 0
}

if [[ "${1:-}" == "--check-skips" ]]; then   # self-test hook: --check-skips <captured-output-file>
  skip_verdict "${2:?usage: --check-skips FILE}"; exit $?
fi

IN=(); OUT=()
while IFS= read -r f; do
  if echo "$f" | grep -qE "$SHIMMED"; then OUT+=("$f (shimmed)")
  elif grep -qE "$PLATFORM_RE" "$f"; then OUT+=("$f")
  else IN+=("$f"); fi
done < <(find Sources -name '*.swift' | sort)

if [[ "${1:-}" == "--list" ]]; then
  echo "== compiled on Linux (${#IN[@]}) =="; printf '  %s\n' "${IN[@]}"
  echo "== excluded / shimmed (${#OUT[@]}) =="; printf '  %s\n' "${OUT[@]}"
  exit 0
fi

SHIMS=(Scripts/linux-shims/AppLogger.swift Scripts/linux-shims/ThumbnailService.swift Scripts/linux-shims/FileManagerTrash.swift Scripts/linux-shims/URLBookmarks.swift Scripts/linux-shims/UndoManager.swift Scripts/linux-shims/ArrayMove.swift)

# Work on a copy: on Linux, URLSession lives in FoundationNetworking, so each
# copied file gets `; import FoundationNetworking` appended to its first
# `import Foundation` line. Same line (no shift), so diagnostics keep the
# real files' line numbers and relative paths.
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
ROOT="$PWD"
for f in "${IN[@]}" "${SHIMS[@]}"; do
  mkdir -p "$WORK/$(dirname "$f")"
  sed '0,/^import Foundation$/s//import Foundation; import FoundationNetworking/' "$f" > "$WORK/$f"
done
COMMON=(-swift-version 5 -I "$ROOT/Scripts/linux-shims/SQLite3")

if [[ "${1:-}" == "--test" ]]; then
  TESTS=(Scripts/linux-tests/*.swift)
  [[ -e "${TESTS[0]}" ]] || { echo "no tests in Scripts/linux-tests" >&2; exit 2; }
  for f in "${TESTS[@]}"; do mkdir -p "$WORK/$(dirname "$f")"; cp "$f" "$WORK/$f"; done
  # Generate main.swift: call every top-level `func runXxxTests()` / `... async`.
  MAIN="$WORK/Scripts/linux-tests/main.swift"
  {
    echo "import Foundation"
    grep -hE '^func run[A-Za-z0-9_]*Tests\(\)' "${TESTS[@]}" | while read -r line; do
      name="$(echo "$line" | sed -E 's/^func (run[A-Za-z0-9_]*Tests)\(\).*/\1/')"
      if echo "$line" | grep -q 'async'; then echo "await $name()"; else echo "$name()"; fi
    done
    echo 'print("\n\(TestStats.checks) checks, \(TestStats.failures) failures")'
    echo 'if TestStats.skips > 0 { print("\(TestStats.skips) real-process scenario(s) skipped") }'
    echo 'let skipFailure = TestStats.skips > 0 && TestStats.requireRealProcess'
    echo 'exit(TestStats.failures == 0 && !skipFailure ? 0 : 1)'
  } > "$MAIN"
  TESTS+=(Scripts/linux-tests/main.swift)
  ( cd "$WORK" && swiftc "${COMMON[@]}" -o "$WORK/core-tests" "${IN[@]}" "${SHIMS[@]}" "${TESTS[@]}" )
  # Output is kept so skipped scenarios can be counted afterwards. PIPESTATUS
  # carries the test binary's own exit code through `tee`.
  set +e
  "$WORK/core-tests" 2>&1 | tee "$WORK/test-output.log"
  status=${PIPESTATUS[0]}
  set -e
  skip_verdict "$WORK/test-output.log" || status=1
  exit "$status"
else
  ( cd "$WORK" && swiftc -typecheck "${COMMON[@]}" "${IN[@]}" "${SHIMS[@]}" )
  echo "core typecheck OK (${#IN[@]} files + ${#SHIMS[@]} shims)"
fi
