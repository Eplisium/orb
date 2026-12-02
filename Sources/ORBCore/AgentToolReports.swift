import Foundation

// MARK: - Line diff (AGENT-6)

/// A small, dependency-free line diff for write previews and results.
package enum UnifiedDiff {
    struct Result: Equatable {
        let added: Int
        let removed: Int
        /// Unified-style hunks (`@@`, ` `, `+`, `-`), capped with a notice.
        let text: String
    }

    package static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private enum Op: Equatable { case same(String), add(String), remove(String) }

    /// Above this many cells the middle section is shown as replaced
    /// wholesale instead of running the quadratic LCS.
    static let lcsCellLimit = 2_000_000

    static func make(old: String, new: String, context: Int = 2, maxLines: Int = 120) -> Result {
        let a = lines(old), b = lines(new)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix,
            a[a.count - 1 - suffix] == b[b.count - 1 - suffix]
        { suffix += 1 }
        let midA = Array(a[prefix..<(a.count - suffix)])
        let midB = Array(b[prefix..<(b.count - suffix)])

        var ops: [Op] = a[0..<prefix].map { .same($0) }
        if midA.count * midB.count <= lcsCellLimit {
            ops += lcs(midA, midB)
        } else {
            ops += midA.map { .remove($0) } + midB.map { .add($0) }
        }
        ops += a[(a.count - suffix)...].map { .same($0) }

        let added = ops.filter {
            if case .add = $0 { return true }; return false
        }.count
        let removed = ops.filter {
            if case .remove = $0 { return true }; return false
        }.count
        guard added + removed > 0 else { return Result(added: 0, removed: 0, text: "") }

        // Group changes into hunks with `context` unchanged lines around them.
        var keep = [Bool](repeating: false, count: ops.count)
        for (index, op) in ops.enumerated() {
            if case .same = op { continue }
            for j in max(0, index - context)...min(ops.count - 1, index + context) { keep[j] = true }
        }
        var output: [String] = []
        var oldLine = 1, newLine = 1
        var index = 0
        while index < ops.count {
            guard keep[index] else {
                if case .same = ops[index] { oldLine += 1; newLine += 1 }
                index += 1
                continue
            }
            var end = index
            while end < ops.count, keep[end] { end += 1 }
            let slice = ops[index..<end]
            let oldCount = slice.filter {
                if case .add = $0 { return false }; return true
            }.count
            let newCount = slice.filter {
                if case .remove = $0 { return false }; return true
            }.count
            output.append("@@ -\(oldLine),\(oldCount) +\(newLine),\(newCount) @@")
            for op in slice {
                switch op {
                case .same(let line): output.append(" " + line); oldLine += 1; newLine += 1
                case .remove(let line): output.append("-" + line); oldLine += 1
                case .add(let line): output.append("+" + line); newLine += 1
                }
            }
            index = end
        }
        var text: String
        if output.count > maxLines {
            text =
                output.prefix(maxLines).joined(separator: "\n")
                + "\n… \(output.count - maxLines) more diff lines not shown …"
        } else {
            text = output.joined(separator: "\n")
        }
        if text.count > 12_000 { text = String(text.prefix(12_000)) + "\n… diff truncated …" }
        return Result(added: added, removed: removed, text: text)
    }

    private static func lcs(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count, m = b.count
        guard n > 0 else { return b.map { .add($0) } }
        guard m > 0 else { return a.map { .remove($0) } }
        var table = [Int](repeating: 0, count: (n + 1) * (m + 1))
        let width = m + 1
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i * width + j] =
                    a[i] == b[j]
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var ops: [Op] = []
        var i = 0, j = 0
        while i < n, j < m {
            if a[i] == b[j] {
                ops.append(.same(a[i])); i += 1; j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                ops.append(.remove(a[i])); i += 1
            } else {
                ops.append(.add(b[j])); j += 1
            }
        }
        while i < n { ops.append(.remove(a[i])); i += 1 }
        while j < m { ops.append(.add(b[j])); j += 1 }
        return ops
    }

    /// Preview of what writing `content` to `url` would change, or nil when
    /// the existing file is unreadable/too large to compare.
    package static func preview(writing content: String, to url: URL) -> (summary: String, diff: String)? {
        let existing: String?
        if FileManager.default.fileExists(atPath: url.path) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= 2_000_000, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            existing = text
        } else {
            existing = nil
        }
        let newLines = lines(content).count
        guard let existing else {
            return ("New file · \(newLines) line\(newLines == 1 ? "" : "s")", "")
        }
        let diff = make(old: existing, new: content)
        if diff.added + diff.removed == 0 { return ("Overwrites with identical content", "") }
        return ("Overwrites existing file · +\(diff.added) −\(diff.removed) lines", diff.text)
    }
}

// MARK: - write_file results and cards (AGENT-6)

/// The text `write_file` returns: what happened, sizes, and a capped diff.
enum WriteFileReport {
    static func make(writing content: String, to url: URL, maxDiffLines: Int = 60) -> String {
        let bytes = content.utf8.count
        let lineCount = UnifiedDiff.lines(content).count
        let size = "\(lineCount) line\(lineCount == 1 ? "" : "s"), \(bytes) bytes"
        guard FileManager.default.fileExists(atPath: url.path) else {
            return "Created \(url.path) (\(size))."
        }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize <= 2_000_000, let existing = try? String(contentsOf: url, encoding: .utf8) else {
            return "Overwrote \(url.path) (\(size)). The previous file was not compared (binary or larger than 2 MB)."
        }
        let diff = UnifiedDiff.make(old: existing, new: content, maxLines: maxDiffLines)
        if diff.added + diff.removed == 0 {
            return "Rewrote \(url.path) with identical content (\(size))."
        }
        return "Modified \(url.path): +\(diff.added) −\(diff.removed) lines (now \(size)).\n\(diff.text)"
    }
}

// MARK: - fetch_url body classification (AGENT-13)

enum FetchBody {
    /// Content types that are never useful as text to the model.
    static func isBinaryMIME(_ mime: String) -> Bool {
        let type = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if type.isEmpty { return false }
        if ["image/", "video/", "audio/", "font/"].contains(where: { type.hasPrefix($0) }) {
            return type != "image/svg+xml"
        }
        return [
            "application/octet-stream", "application/zip", "application/gzip", "application/x-gzip",
            "application/pdf", "application/x-apple-diskimage", "application/x-iso9660-image",
            "application/x-tar", "application/vnd.rar", "application/x-7z-compressed",
            "application/x-msdownload", "application/wasm",
        ].contains(type)
    }

    /// Strict UTF-8 without NUL bytes. When the body was cut off, up to three
    /// trailing bytes of an incomplete character are ignored.
    static func looksLikeText(_ data: Data, truncated: Bool) -> Bool {
        if data.isEmpty { return true }
        if data.contains(0) { return false }
        if String(data: data, encoding: .utf8) != nil { return true }
        guard truncated else { return false }
        for drop in 1...3 where data.count > drop {
            if String(data: data.dropLast(drop), encoding: .utf8) != nil { return true }
        }
        return false
    }
}
