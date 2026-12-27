import Foundation

/// How long things took, without any words, names or pictures. One line for each request, step and task.
struct Measure: Encodable {
    enum Kind: String, Encodable { case request, step, task }

    let kind: Kind
    var step: Int?
    var verb: String?
    /// A request sent before the sentence ended, or a step that uses its answer.
    var early: Bool?
    /// Milliseconds for the picture and the controls, for the answer, and for the action.
    var look: Int?, think: Int?, act: Int?
    /// Whether the last action changed the screen. Then `look` is also how long it took to see its result.
    var changed: Bool?
    /// Missing if the request was given up, although it may still cost something.
    var usage: Usage?
    var imageKB: Int?
    /// How it ended, such as "done", "stale" or an error code.
    var result = ""
    /// For a task: until the first action was carried out, and until the end.
    var first: Int?, total: Int?
}

/// What planner.py reports about one request.
struct Usage: Codable, Equatable {
    let first_ms: Int, model_ms: Int, input_tokens: Int, output_tokens: Int, cached_tokens: Int
}

enum Metrics {
    static let file = Memory.folder.appending(path: "metrics.jsonl")
    private static let limit = 2_000_000

    /// Starts over when the file is full, keeping one older file.
    static func add(_ measure: Measure, to file: URL = file) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard var line = try? encoder.encode(measure) else { return }
        line.append(UInt8(ascii: "\n"))
        let files = FileManager.default, size = (try? files.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        if size > limit {
            let old = file.appendingPathExtension("old")
            try? files.removeItem(at: old)
            try? files.moveItem(at: file, to: old)
        }
        if !files.fileExists(atPath: file.path) { files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }
}
