import Foundation

/// Line-based reader/merger for `~/.terraformrc` (HCL). Only top-level attributes are considered;
/// blocks such as `provider_installation { … }` are skipped by tracking brace depth.
enum TerraformRC {
    static let cacheDirKey = "plugin_cache_dir"
    static let lockFileKey = "plugin_cache_may_break_dependency_lock_file"
    static let defaultCacheDir = "$HOME/.terraform.d/plugin-cache"

    /// Raw value of a top-level attribute, quotes removed.
    static func value(of key: String, in text: String) -> String? {
        var depth = 0
        for rawLine in text.components(separatedBy: "\n") {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if depth == 0, let (name, value) = attribute(line), name == key {
                return value.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            }
            depth += line.filter { $0 == "{" }.count - line.filter { $0 == "}" }.count
            depth = max(0, depth)
        }
        return nil
    }

    /// Appends missing keys; existing values (even a different cache dir) are kept. nil = nothing to add.
    static func merged(_ text: String?) -> String? {
        let original = text ?? ""
        var additions: [String] = []
        if value(of: cacheDirKey, in: original) == nil {
            additions.append("\(cacheDirKey) = \"\(defaultCacheDir)\"")
        }
        if value(of: lockFileKey, in: original) == nil {
            additions.append("\(lockFileKey) = true")
        }
        guard !additions.isEmpty else { return nil }
        var result = original
        if !result.isEmpty && !result.hasSuffix("\n") { result += "\n" }
        if !result.isEmpty && !result.hasSuffix("\n\n") { result += "\n" }
        result += "# Added by diskcare doctor: share provider binaries across all Terraform working dirs.\n"
        result += additions.joined(separator: "\n") + "\n"
        return result
    }

    /// Expands `$HOME` / `${HOME}` / `~` the way Terraform does for `plugin_cache_dir`.
    static func expand(_ path: String, home: String) -> String {
        var path = path.replacingOccurrences(of: "${HOME}", with: home).replacingOccurrences(of: "$HOME", with: home)
        if path.hasPrefix("~/") { path = home + path.dropFirst() }
        return path
    }

    private static func stripComment(_ line: String) -> String {
        var inString = false
        var previous: Character?
        for index in line.indices {
            let character = line[index]
            if character == "\"" && previous != "\\" { inString.toggle() }
            if !inString {
                if character == "#" { return String(line[..<index]) }
                if character == "/" && previous == "/" { return String(line[..<line.index(before: index)]) }
            }
            previous = character
        }
        return line
    }

    private static func attribute(_ line: String) -> (String, String)? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let name = line[..<equals].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        return (name, String(line[line.index(after: equals)...]))
    }
}

/// Line-based reader/merger for Cargo's `config.toml`, aware of tables and dotted keys.
enum CargoConfig {
    /// `build.target-dir`, whether written as `[build] target-dir`, `build.target-dir` or `build = { target-dir = … }`.
    static func targetDir(in text: String) -> String? {
        value(of: "build.target-dir", in: text)
    }

    /// A string value by dotted key (`build.build-dir`), in any of the spellings `targetDir` accepts.
    static func value(of dottedKey: String, in text: String) -> String? {
        let parts = dottedKey.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let (parent, leaf) = (parts[0], parts[1])
        var table = ""
        for rawLine in text.components(separatedBy: "\n") {
            let line = content(rawLine)
            if let header = tableHeader(line) {
                table = header
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = normalizeKey(String(line[..<equals]))
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let fullKey = table.isEmpty ? key : table + "." + key
            if fullKey == dottedKey { return unquote(value) }
            if fullKey == parent, value.hasPrefix("{"),
               let range = value.range(of: NSRegularExpression.escapedPattern(for: leaf) + #"\s*=\s*"[^"]*""#, options: .regularExpression) {
                return unquote(String(value[range].split(separator: "=", maxSplits: 1)[1]))
            }
        }
        return nil
    }

    /// Adds `key` under an existing `[build]` table, or appends a new table. nil = already set.
    static func merged(_ text: String?, key: String, value: String, comment: String) -> String? {
        let original = text ?? ""
        guard self.value(of: "build." + key, in: original) == nil else { return nil }
        // A file with Windows line endings keeps them.
        // ("\r\n" is one Character in Swift: compare whole strings, never drop single characters.)
        let crlf = original.contains("\r\n")
        let newline = crlf ? "\r\n" : "\n"
        let entry = "\(key) = \"\(value)\"  # \(comment)"
        var lines = original.components(separatedBy: "\n")
        if let header = lines.firstIndex(where: { tableHeader(content($0)) == "build" }) {
            lines.insert(entry + (crlf ? "\r" : ""), at: header + 1)
            return lines.joined(separator: "\n")
        }
        var result = original
        if !result.isEmpty && !result.hasSuffix(newline) { result += newline }
        if !result.isEmpty && !result.hasSuffix(newline + newline) { result += newline }
        return result + "[build]" + newline + entry + newline
    }

    /// Marks lines diskcare doctor wrote; only such lines are ever removed again.
    static let doctorMarker = "(added by diskcare doctor)"

    /// Removes the `build.target-dir` / `build.build-dir` lines an older diskcare doctor added (their
    /// comment carries `doctorMarker`), and a `[build]` table left empty by that. Lines without the
    /// marker, and inline tables (`build = { … }`), are never touched.
    /// - Returns: the new text and the removed dotted keys; nil when there is nothing to remove.
    static func removingDoctorBuildDirs(_ text: String) -> (text: String, removedKeys: [String])? {
        var lines = text.components(separatedBy: "\n")
        var table = ""
        var removed: [(index: Int, key: String)] = []
        for (index, rawLine) in lines.enumerated() {
            let line = content(rawLine)
            if let header = tableHeader(line) {
                table = header
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = normalizeKey(String(line[..<equals]))
            let fullKey = table.isEmpty ? key : table + "." + key
            let comment = rawLine.dropFirst(stripComment(rawLine).count)
            guard ["build.target-dir", "build.build-dir"].contains(fullKey), comment.contains(doctorMarker) else { continue }
            removed.append((index, fullKey))
        }
        guard !removed.isEmpty else { return nil }
        for index in removed.map(\.index).reversed() { lines.remove(at: index) }
        dropEmptyBuildTable(&lines)
        return (lines.joined(separator: "\n"), removed.map(\.key))
    }

    /// Removes a `[build]` header whose table has nothing but blank lines left, those blank lines
    /// included: the blank line before it then separates the neighbouring tables.
    private static func dropEmptyBuildTable(_ lines: inout [String]) {
        guard let header = lines.firstIndex(where: { tableHeader(content($0)) == "build" }) else { return }
        let next = lines[(header + 1)...].firstIndex { tableHeader(content($0)) != nil } ?? lines.endIndex
        guard lines[(header + 1)..<next].allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return }
        let endsWithNewline = lines.count > 1 && lines.last == ""
        lines.removeSubrange(header..<next)
        guard endsWithNewline, let last = lines.last else { return }
        // A blank line that separated the tables now ends the file (a CRLF one is "\r").
        if last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines[lines.count - 1] = "" } else { lines.append("") }
    }

    /// A line without its comment and surrounding whitespace, including the `\r` of CRLF line endings.
    private static func content(_ line: String) -> String {
        stripComment(line).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `[build]` → "build"; array tables (`[[bin]]`) are returned too so their keys are not mistaken for top-level ones.
    private static func tableHeader(_ line: String) -> String? {
        guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
        let name = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        return name.split(separator: ".").map { normalizeKey(String($0)) }.joined(separator: ".")
    }

    private static func normalizeKey(_ key: String) -> String {
        key.split(separator: ".").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) }.joined(separator: ".")
    }

    private static func unquote(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        for index in line.indices {
            let character = line[index]
            if character == "\"" || character == "'" {
                if quote == nil { quote = character } else if quote == character { quote = nil }
            } else if character == "#" && quote == nil {
                return String(line[..<index])
            }
        }
        return line
    }
}
