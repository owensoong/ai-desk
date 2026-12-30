import Foundation
import Darwin

typealias JSON = [String: Any]

struct DeskError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Settings {
    static let args = Array(CommandLine.arguments.dropFirst())
    static let testing = args.contains("--test-root")
    static var silent: Bool { testing || args.contains("--background") }
    static func after(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i+1 < args.count else { return nil }
        return args[i+1]
    }

    static func workDir() throws -> URL {
        let fm = FileManager.default
        let dir: URL
        if testing {
            guard let raw = after("--test-root"), raw.hasPrefix("/"), raw.utf8.count < 90 else { throw DeskError("Bad test path") }
            guard let resolved = realpath(raw, nil) else { throw DeskError("Missing test directory") }
            defer { free(resolved) }
            let path = String(cString: resolved)
            guard path.hasPrefix("/private/tmp/ai-desk-") || path.hasPrefix("/private/tmp/aidesk-") else { throw DeskError("Expected /private/tmp/ai-desk-*") }
            dir = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AI Desk", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var s = stat()
        guard lstat(dir.path, &s) == 0, s.st_uid == getuid(),
              (s.st_mode & S_IFMT) == S_IFDIR, s.st_mode & 0o077 == 0 else {
            throw DeskError("AI Desk 需要本人专用的目录（权限 700）。")
        }
        return dir
    }

    static func emit(_ value: JSON, to file: FileHandle = .standardOutput) {
        if var data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            data.append(0x0a)
            try? file.write(contentsOf: data)
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String, _ fallback: String = "") -> String { self[key] as? String ?? fallback }
    static func rejected(_ reason: String) -> JSON { ["ok": false, "error": reason] }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var deskTitle: String {
        let clean = self.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) }
        return String(String(clean).trimmed.prefix(90))
    }
    var safeURL: String {
        guard var p = URLComponents(string: self), ["https","http"].contains(p.scheme?.lowercased() ?? ""), p.host != nil else { return "desk:home" }
        p.user = nil; p.password = nil; p.query = nil; p.fragment = nil
        return String((p.string ?? "").prefix(2048))
    }
}

func deskCode() -> String {
    let a = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
    return String((0..<10).map { _ in a.randomElement()! })
}
