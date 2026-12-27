import AppKit

/// Text files the user can read and change. planner.py reads both for every request, so a change counts at once.
enum Memory: String {
    case words, memory

    static let folder = URL.applicationSupportDirectory.appending(path: "Cielibredive")
    private static let limit = 6000

    private var header: String {
        switch self {
        case .words: return "# 常用词，每行一个，保存后马上生效。会随指令发给 DeepSeek；# 开头的行不发送。\n"
        case .memory: return "# 长期记忆，每行一件事，保存后马上生效。会随指令发给 DeepSeek；# 开头的行不发送。\n"
        }
    }

    private func file(in folder: URL) -> URL { folder.appending(path: rawValue + ".txt") }

    private func text(in folder: URL) throws -> String {
        let file = file(in: folder)
        return FileManager.default.fileExists(atPath: file.path) ? try String(contentsOf: file, encoding: .utf8) : header
    }

    private func write(_ text: String, in folder: URL) throws {
        let file = file(in: folder)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func edit() {
        let file = file(in: Self.folder)
        if !FileManager.default.fileExists(atPath: file.path) { try? write(header, in: Self.folder) }
        NSWorkspace.shared.open(file)
    }

    /// Whether `heard` ends inside a longer listed name, as "打开信息" does if 信息论 is listed. The rest may still be coming.
    /// "Safari浏览器 Safari" is one thing, so there "打开 Safari" is complete.
    func goesOn(after heard: String, in folder: URL = folder) -> Bool {
        let heard = Ear.Phrase.plain(heard)
        return lines(in: folder).contains { line in
            let names = line.map(Ear.Phrase.plain)
            return names.contains { name in
                name.count > 2 && (2..<name.count).map { String(name.prefix($0)) }.contains { heard.hasSuffix($0) && !names.contains($0) }
            }
        }
    }

    /// The other names of the same thing: a line such as "信息论 Information Theory" lists one thing, and the first or last words
    /// of it are a name.
    func names(of name: String, in folder: URL = folder) -> [String] {
        let name = Ear.Phrase.plain(name)
        guard !name.isEmpty else { return [] }
        return lines(in: folder).flatMap { words in
            let parts = (1...words.count).flatMap { [words.prefix($0), words.suffix($0)] }.map { $0.joined(separator: " ") }
            return parts.contains { Ear.Phrase.plain($0) == name } ? parts : []
        }
    }

    /// The words of each line that is not a comment.
    private func lines(in folder: URL) -> [[String]] {
        ((try? text(in: folder)) ?? "").split(separator: "\n").filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: " ").map(String.init) }.filter { !$0.isEmpty }
    }

    /// Adds one line. False when the file is full or cannot be read, so nothing in it is ever lost.
    func add(_ line: String, in folder: URL = folder) -> Bool {
        let line = line.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#"), var text = try? text(in: folder) else { return false }
        if text.split(separator: "\n").contains(Substring(line)) { return true }
        if !text.hasSuffix("\n") { text += "\n" }
        text += line + "\n"
        return text.count <= Self.limit && (try? write(text, in: folder)) != nil
    }
}
