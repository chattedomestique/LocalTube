import Foundation

// Linux stand-in for Utilities/AppLogger.swift (which uses Apple's os.log).
// Same public surface; prints to stderr. Used only by Scripts/typecheck-core.sh.
enum AppLogger {
    static func setup() {}
    static func info(_ message: String)  { FileHandle.standardError.write(Data("[INFO] \(message)\n".utf8)) }
    static func debug(_ message: String) { FileHandle.standardError.write(Data("[DEBUG] \(message)\n".utf8)) }
    static func error(_ message: String) { FileHandle.standardError.write(Data("[ERROR] \(message)\n".utf8)) }
}
