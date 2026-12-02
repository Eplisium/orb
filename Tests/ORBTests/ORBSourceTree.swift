import Foundation

/// Finds ORB's own source files for the source-audit tests.
///
/// The app is split into SwiftPM modules (`Sources/ORB`, `Sources/ORBCore`,
/// `Sources/ORBDesign`). Audits name files by their historical path relative
/// to `Sources/ORB` (e.g. `"ChatView.swift"`, `"DesignSystem/StudioUI.swift"`);
/// `url(_:)` resolves that against every module directory, then by unique file
/// name, so an audit keeps reading the file after it moves between modules.
enum ORBSourceTree {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let moduleDirectories = ["ORB", "ORBCore", "ORBDesign"]

    static var moduleRoots: [URL] {
        moduleDirectories.map { packageRoot.appendingPathComponent("Sources/\($0)") }
    }

    /// Every Swift file in every module, with its path relative to its module root.
    static func swiftFiles() -> [(relative: String, url: URL)] {
        var out: [(relative: String, url: URL)] = []
        for root in moduleRoots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                out.append((String(url.path.dropFirst(root.path.count + 1)), url))
            }
        }
        return out
    }

    static func url(_ relative: String) -> URL? {
        for root in moduleRoots {
            let candidate = root.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        let name = (relative as NSString).lastPathComponent
        let matches = swiftFiles().filter { $0.url.lastPathComponent == name }
        return matches.count == 1 ? matches[0].url : nil
    }

    static func read(_ relative: String) -> String? {
        url(relative).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    struct Missing: Error, CustomStringConvertible {
        let relative: String
        var description: String { "source file not found in any module: \(relative)" }
    }

    static func readOrThrow(_ relative: String) throws -> String {
        guard let url = url(relative) else { throw Missing(relative: relative) }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
