import Foundation

/// Hears a finished phrase again with a bilingual model in a local child process.
/// Any problem gives nil, and the caller keeps what it already has.
@MainActor
final class Transcriber {
    private struct Answer: Decodable { let text: String?, language: String?, ready: Bool?, backend: String? }

    nonisolated static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Cielibredive/models/sense-voice")

    private let root: URL
    private let model: URL
    private(set) var activeBackend: String?
    private var unavailable = false
    private let fallback: Bool
    private var child: Process?
    private var input: FileHandle?
    private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator?
    private var last: Task<String?, Never>?

    nonisolated static func installed(at root: URL) -> URL? {
        let local = root.appendingPathComponent(".phase0/asr-local")
        let preference = try? String(contentsOf: local.appendingPathComponent("backend"), encoding: .utf8)
        let name = ProcessInfo.processInfo.environment["CIELIBREDIVE_ASR"]
            ?? preference?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "qwen17"
        let options = ["qwen06": "Qwen3-ASR-0.6B-8bit", "qwen17": "Qwen3-ASR-1.7B-8bit"]
        guard let directory = options[name],
              FileManager.default.fileExists(atPath: local.appendingPathComponent("lib/mlx_audio").path) else { return nil }
        let candidate = local.appendingPathComponent(directory)
        let file = candidate.appendingPathComponent("model.safetensors")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size == (name == "qwen17" ? 2463307541 : 1006229426) else { return nil }
        return candidate
    }

    init(root: URL, model: URL? = nil) {
        self.root = root
        let installed = Self.installed(at: root)
        self.model = model ?? installed ?? Self.folder
        fallback = model == nil && installed != nil
    }

    /// Loads the model, so the first phrase does not wait for it.
    func start() {
        let model = unavailable ? Self.folder : self.model
        guard child?.isRunning != true, FileManager.default.fileExists(atPath: model.path) else { return }
        // Writing to a child that has died must be an error, not the end of this app.
        signal(SIGPIPE, SIG_IGN)
        let child = Process(), input = Pipe(), output = Pipe()
        child.currentDirectoryURL = root
        child.environment = ["PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1", "PYTHONPATH": root.appendingPathComponent("src").path]
        if fallback && !unavailable {
            let local = root.appendingPathComponent(".phase0/asr-local").path
            child.environment?["HOME"] = local
            child.environment?["TMPDIR"] = local
        }
        child.executableURL = root.appendingPathComponent(".venv/bin/python")
        child.arguments = ["-B", "-m", "cielibredive.transcribe", model.path]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        guard (try? child.run()) != nil else {
            if fallback { unavailable = true }
            return
        }
        self.child = child
        self.input = input.fileHandleForWriting
        lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        last = Task {
            let reply = await self.answer(from: child, within: .seconds(30))
            guard self.child === child else { return nil }
            guard reply?.ready == true, let backend = reply?.backend else {
                self.invalidate(child)
                return nil
            }
            self.activeBackend = backend
            return nil
        }
    }

    private func invalidate(_ process: Process) {
        guard child === process else { return }
        if fallback { unavailable = true }
        stop()
    }

    func stop() {
        activeBackend = nil
        if child?.isRunning == true { child?.terminate() }
        (child, input, lines, last) = (nil, nil, nil, nil)
    }

    /// 16 kHz mono 16-bit samples. Empty if nothing was said in a language the user speaks.
    func text(for audio: Data) async -> String? {
        guard !audio.isEmpty, audio.count <= 28 * 32000, audio.count.isMultiple(of: 2), !Task.isCancelled else { return nil }
        let retry = fallback && !unavailable
        let result = await decode(audio)
        if retry && unavailable && !Task.isCancelled { return await decode(audio) }
        return result
    }

    private func decode(_ audio: Data) async -> String? {
        start()
        guard let child, let input else { return nil }
        let earlier = last
        let task = Task { () -> String? in
            // One at a time, so every answer belongs to its question.
            _ = await earlier?.value
            guard self.child === child else { return nil }
            var message = withUnsafeBytes(of: UInt32(audio.count).littleEndian) { Data($0) }
            message.append(audio)
            // Bound the write too. A stalled reader can fill a pipe before the first answer.
            let watchdog = Task {
                try await Task.sleep(for: .seconds(self.fallback && !self.unavailable ? 12 : 4))
                self.invalidate(child)
            }
            defer { watchdog.cancel() }
            let sent = await Task.detached { [message] in (try? input.write(contentsOf: message)) != nil }.value
            guard sent, let answer = await self.answer(from: child, within: .seconds(12)) else {
                self.invalidate(child)
                return nil
            }
            return ["zh", "en", "yue", "auto"].contains(answer.language) ? answer.text ?? "" : ""
        }
        last = task
        return await task.value
    }

    @discardableResult
    private func answer(from child: Process, within limit: Duration) async -> Answer? {
        let timeout = Task { try await Task.sleep(for: limit); self.invalidate(child) }
        defer { timeout.cancel() }
        guard self.child === child, var iterator = lines else { return nil }
        let line = try? await iterator.next()
        guard self.child === child else { return nil }
        lines = iterator
        return line.flatMap { try? JSONDecoder().decode(Answer.self, from: Data($0.utf8)) }
    }
}
