import Foundation

// MARK: - Bridge input limits (security SEC-15)
//
// The WebUI is not a trust boundary. Every free-text value that crosses the
// bridge is bounded here before it can reach SQLite, a file name, a URL or a
// process argument, and then travel back out through every `stateUpdate`.
// Pure helpers: unit-tested on Linux (Scripts/linux-tests/BridgeInputLimitsTests.swift).

enum BridgeInputLimits {

    // MARK: Limits

    /// `addVideoURLs`: URLs per request (existing cap) and characters per URL.
    static let maxURLsPerRequest = 50
    static let maxURLLength = 300
    static let maxChannelNameLength = 100
    static let maxProfileNameLength = 60
    static let maxPlaylistNameLength = 60
    static let maxEmojiLength = 16
    static let maxIconLength = 40
    static let maxColorLength = 24
    /// Lists of ids (profile channels, playlist order). A list longer than
    /// this is refused outright, never truncated: a half-applied reorder
    /// would silently drop entries.
    static let maxIdListCount = 2000
    /// Absolute path strings coming from the WebUI (relocation target).
    static let maxPathBytes = 4096

    // MARK: Text

    /// True if the string contains a control character (Unicode category Cc:
    /// NUL, tab, newline, ESC, DEL ...) or a line/paragraph separator
    /// (U+2028, U+2029). Such characters forge log lines, break single-line UI
    /// and have no place in a name.
    static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control
                || scalar.value == 0x2028 || scalar.value == 0x2029
        }
    }

    /// A display name: whitespace-trimmed, non-empty, at most `maxLength`
    /// characters (grapheme clusters) and free of control characters.
    /// nil = reject. The trimmed text is returned.
    static func cleanName(_ raw: String, maxLength: Int) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLength, !hasControlCharacters(trimmed) else { return nil }
        return trimmed
    }

    /// An emoji label: at most `maxEmojiLength` characters (a ZWJ family
    /// emoji is ONE character) and 64 UTF-8 bytes, no control characters.
    /// The empty string is valid ("clear it"). nil = reject.
    static func cleanEmoji(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxEmojiLength, trimmed.utf8.count <= 64,
              !hasControlCharacters(trimmed) else { return nil }
        return trimmed
    }

    /// An identifier-like token (icon name, colour key or `#RRGGBB`):
    /// 1...maxLength characters from `[A-Za-z0-9_#-]`. The empty string is
    /// valid ("clear it"). nil = reject.
    static func cleanToken(_ raw: String, maxLength: Int) -> String? {
        if raw.isEmpty { return "" }
        guard raw.utf8.count <= maxLength else { return nil }
        let ok = raw.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
                || b == 95 || b == 45 || b == 35
        }
        return ok ? raw : nil
    }

    // MARK: URLs

    /// One pasted video URL: whitespace-trimmed, 1...maxURLLength characters,
    /// no control characters inside. nil = skip it.
    static func acceptableVideoURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxURLLength, !hasControlCharacters(trimmed) else { return nil }
        return trimmed
    }

    // MARK: Ids and paths

    /// Parses a list of UUID strings. nil when the list is longer than
    /// `maxIdListCount` (refuse, do not truncate); unparsable entries are
    /// dropped, as the handlers always did.
    static func uuidList(_ raw: [String]) -> [UUID]? {
        guard raw.count <= maxIdListCount else { return nil }
        return raw.compactMap(UUID.init(uuidString:))
    }

    /// A path string from JS: non-empty, bounded, no NUL.
    static func isAcceptablePath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= maxPathBytes && !path.contains("\0")
    }

    /// An OPTIONAL id in a payload (RB-6): "not given" and "given but
    /// unusable" are different. A handler that turned a malformed id into
    /// "no id" would widen its scope (every channel instead of one).
    enum OptionalId: Equatable {
        /// Key missing or null.
        case absent
        case valid(UUID)
        /// Present, but not a UUID string. The handler must refuse.
        case invalid
    }

    static func optionalUUID(_ raw: Any?) -> OptionalId {
        guard let raw, !(raw is NSNull) else { return .absent }
        guard let text = raw as? String, let id = UUID(uuidString: text) else { return .invalid }
        return .valid(id)
    }
}
