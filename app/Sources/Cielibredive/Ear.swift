@preconcurrency import AVFoundation
import Speech

/// Turns the microphone into sentences on this Mac. Audio is never stored or sent anywhere.
/// The system dictation gives live words and the pauses. `refine` then hears each phrase again in both languages.
@MainActor
final class Ear: ObservableObject {
    /// One phrase as two recognizers understood it. They rarely get the same word wrong.
    struct Phrase: Equatable, ExpressibleByStringLiteral {
        let text: String
        let other: String

        init(_ text: String, other: String = "") {
            self.text = text
            self.other = Self.plain(other) == Self.plain(text) ? "" : other
        }

        init(stringLiteral text: String) { self.init(text) }

        /// Without case, spaces and punctuation.
        static func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

        /// For the model, which can weigh both against the screen.
        var goal: String { other.isEmpty ? text : "\(text) (a second recognizer heard: \(other))" }
    }

    enum Event: Equatable {
        /// A short pause. The speaker may go on, so this is only good for preparing.
        case pause(Phrase)
        case sentence(Phrase)
    }

    struct Audio {
        let stream: AsyncStream<AnalyzerInput>
        let stop: @Sendable () -> Void
    }

    typealias Refine = (Data) async -> String?
    typealias Source = (AVAudioFormat, @escaping @Sendable (Float) -> Void) async throws -> Audio

    static let pause = Duration.milliseconds(350)
    static let end = Duration.milliseconds(750)
    /// How long the bar keeps what was heard.
    static let shown = Duration.seconds(3)
    /// The text lags behind the voice, so a phrase ends only in silence. A noisy room must not keep it open for ever.
    static let silence = 0.6, patience = Duration.milliseconds(1500)

    @Published private(set) var listening = false
    @Published private(set) var words = ""
    /// 0 to 1.
    @Published private(set) var level: Float = 0

    var heard: (Event) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }

    private let drafts: Bool
    private let source: Source
    private let refine: Refine
    private let recording = Recording()
    private var task: Task<Void, Never>?
    private var quiet: Task<Void, Never>?
    /// The dictation's own wording, which `words` may have replaced with a better one.
    private var raw = ""
    private var consumed = 0.0, latest = 0.0
    /// Where the audio of this phrase begins, and where the last one ended.
    private var onset = 0.0, ended = 0.0

    nonisolated static var useDrafts: Bool {
        if let value = ProcessInfo.processInfo.environment["CIELIBREDIVE_DRAFTS"] { return value != "0" }
        // Same bundle layout as App.root. Unpackaged tests and Macs without MLX retain dictation.
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return Transcriber.installed(at: root) == nil
    }

    init(drafts: Bool = Ear.useDrafts,
         refine: @escaping Refine = { _ in nil }, source: @escaping Source = Microphone.open) {
        self.drafts = drafts
        self.refine = refine
        self.source = source
    }

    func start() {
        guard task == nil else { return }
        listening = true
        task = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let began = ContinuousClock.now
                    if self?.drafts == true { try await self?.session() }
                    else { try await self?.localSession() }
                    // A session also ends when the input device changes. Ending at once means it does not work.
                    if !Task.isCancelled, .now - began < .seconds(1) { throw Failure("microphone") }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                stop()
                failed((error as? Failure)?.code ?? "microphone")
            }
        }
    }

    /// Dismiss the last displayed words without interrupting capture or recognition.
    func dismissWords() { words = "" }

    func stop() {
        task?.cancel()
        quiet?.cancel()
        (task, quiet) = (nil, nil)
        (listening, words, raw, level) = (false, "", "", 0)
    }

    /// Without Apple dictation, even a phrase with no system transcript reaches the local decoder.
    private func localSession() async throws {
        let audio = try await source(Recording.format) { [weak self] value in
            Task { @MainActor in if let self, self.listening { self.level = value } }
        }
        defer { audio.stop(); quiet?.cancel(); words = "" }
        let recording = Recording()
        recording.reset(keeping: Recording.format)
        var missed = 0
        for await input in audio.stream {
            try Task.checkCancellation()
            recording.add(input.buffer)
            guard let pcm = recording.takeSentence() else { continue }
            // Nil is a recognizer that does not work. Nothing said, such as a cough, is an answer like any other.
            guard let result = await refine(pcm) else {
                missed += 1
                if missed >= 3 { throw Failure("microphone") }
                continue
            }
            missed = 0
            try Task.checkCancellation()
            guard !result.isEmpty else { continue }
            words = result
            quiet?.cancel()
            quiet = Task { if (try? await Task.sleep(for: Self.shown)) != nil { words = "" } }
            heard(.sentence(Phrase(result)))
        }
    }

    private func session() async throws {
        defer { quiet?.cancel(); raw = ""; words = "" }
        let preferred = ProcessInfo.processInfo.environment["CIELIBREDIVE_DICTATION_LOCALE"]
            ?? Locale.preferredLanguages.first ?? "zh_CN"
        let wanted = Locale(identifier: preferred.hasPrefix("en") || preferred.hasPrefix("zh") ? preferred : "zh_CN")
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: wanted) ?? Locale(identifier: "zh_CN")
        let transcriber = DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [],
                                               reportingOptions: [.volatileResults], attributeOptions: [])
        if let missing = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await missing.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw Failure("microphone") }
        try Task.checkCancellation()
        let audio = try await source(format) { [weak self] level in
            Task { @MainActor in if let self, self.listening { self.level = level } }
        }
        defer { audio.stop() }
        try Task.checkCancellation()

        (consumed, latest, ended) = (0, 0, 0)
        recording.reset(keeping: format)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let feed = Task { [recording] in
            _ = try await analyzer.analyzeSequence(audio.stream.map { recording.add($0.buffer); return $0 })
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        try await withTaskCancellationHandler {
            for try await result in transcriber.results {
                try Task.checkCancellation()
                take(String(result.text.characters), from: result.range.start.seconds, to: result.range.end.seconds, analyzer)
            }
            try await feed.value
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private func take(_ text: String, from start: Double, to end: Double, _ analyzer: SpeechAnalyzer) {
        // Late corrections of a sentence that was already handed over.
        guard start >= consumed - 0.05 else { return }
        latest = end
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != raw else { return }
        // The first words arrive late, and sometimes the dictation misses them.
        if raw.isEmpty { onset = max(ended, start - 0.4) }
        (raw, words) = (text, text)
        quiet?.cancel()
        quiet = Task {
            guard (try? await Task.sleep(for: Self.pause)) != nil else { return }
            let paused = ContinuousClock.now
            heard(.pause(Phrase(text)))
            guard (try? await Task.sleep(until: paused + Self.end)) != nil else { return }
            while recording.silence < Self.silence, .now < paused + Self.patience {
                guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { return }
            }
            // Never turn a timeout in the middle of speech into a command.
            guard recording.silence >= Self.silence else { return }
            let boundary = recording.now
            let phrase = await again(text)
            guard !Task.isCancelled, recording.now - recording.silence <= boundary else { return }
            (consumed, ended, words, raw) = (latest, boundary, "", "")
            heard(.sentence(phrase))
            try? await analyzer.finalize(through: nil)
        }
    }

    private func again(_ text: String) async -> Phrase {
        guard let audio = recording.audio(from: onset), let better = await refine(audio), !better.isEmpty else { return Phrase(text) }
        return Phrase(better, other: text)
    }
}

/// The last half minute of audio, in memory only.
final class Recording: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var firstSound: Int?
    private var voiced = 0
    private static let rate = 16000
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var dropped = 0
    private var usable = false
    /// The loudness of the room, and the time anything was last clearly louder.
    private var room: Float = 0, sound = 0.0

    func reset(keeping format: AVAudioFormat) {
        lock.withLock {
            (samples, dropped, room, sound) = ([], 0, 0.003, 0)
            (firstSound, voiced) = (nil, 0)
            usable = format.commonFormat == .pcmFormatInt16 && format.sampleRate == Double(Self.rate) && format.channelCount == 1
            converter = usable ? nil : AVAudioConverter(from: format, to: Self.format)
            usable = usable || converter != nil
        }
    }

    func add(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard usable else { return }
            let normalized = converter.map { Microphone.convert(buffer, with: $0, to: Self.format) } ?? buffer
            guard let buffer = normalized, let data = buffer.int16ChannelData?[0] else { return }
            let count = Int(buffer.frameLength), new = UnsafeBufferPointer(start: data, count: count)
            samples += new
            let sum = new.reduce(Float(0)) { $0 + (Float($1) / 32768) * (Float($1) / 32768) }
            let loudness = max((sum / Float(max(count, 1))).squareRoot(), 0.001)
            // Falls at once and rises slowly, so a long sentence does not count as the room.
            room = min(loudness, room * (1 + 0.05 * Float(count) / Float(Self.rate)))
            if loudness > room * 3 {
                if firstSound == nil { firstSound = max(dropped, dropped + samples.count - count - Self.rate / 4) }
                voiced += count
                sound = Double(dropped + samples.count) / Double(Self.rate)
            }
            let extra = samples.count - 40 * Self.rate
            // Trim rarely, because removing from the front moves everything else.
            if extra > 10 * Self.rate { samples.removeFirst(extra); dropped += extra }
        }
    }

    /// 900 ms of quiet joins a short breath. Ignore clicks and discard overlong input as a whole.
    func takeSentence() -> Data? {
        lock.withLock {
            guard let start = firstSound, Double(dropped + samples.count) / Double(Self.rate) - sound >= 0.9 else { return nil }
            defer { firstSound = nil; voiced = 0 }
            let first = start - dropped
            guard voiced >= Self.rate / 8, first >= 0, samples.count - first <= 28 * Self.rate else { return nil }
            return samples[first...].withUnsafeBytes { Data($0) }
        }
    }

    /// Seconds since listening began, on the same clock as the dictation results.
    var now: Double { lock.withLock { Double(dropped + samples.count) / Double(Self.rate) } }

    /// Seconds since the last sound. Endless when this format cannot be measured.
    var silence: Double { lock.withLock { usable ? Double(dropped + samples.count) / Double(Self.rate) - sound : .infinity } }

    /// Nil when the phrase is too long for the model or no longer here.
    func audio(from start: Double) -> Data? {
        lock.withLock {
            let first = Int(start * Double(Self.rate)) - dropped
            guard usable, first >= 0, first < samples.count, samples.count - first <= 28 * Self.rate else { return nil }
            // The endpoint delay is useful to decide when to stop, not as model input.
            let tail = max(0, min(Self.rate / 2, dropped + samples.count - Int(sound * Double(Self.rate)) - Self.rate / 4))
            let end = samples.count - tail
            guard end > first else { return nil }
            return samples[first..<end].withUnsafeBytes { Data($0) }
        }
    }
}

/// Outside the main actor, because Core Audio calls the tap on its own thread.
enum Microphone {
    static func open(_ format: AVAudioFormat, level: @escaping @Sendable (Float) -> Void) async throws -> Ear.Audio {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw Failure("microphone_permission") }
        let engine = AVAudioEngine(), input = engine.inputNode, native = input.outputFormat(forBus: 0)
        guard native.sampleRate > 0, native.channelCount > 0, let converter = AVAudioConverter(from: native, to: format) else {
            throw Failure("microphone")
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input.installTap(onBus: 0, bufferSize: 2048, format: native) { buffer, _ in
            level(loudness(buffer))
            if let converted = convert(buffer, with: converter, to: format) { continuation.yield(AnalyzerInput(buffer: converted)) }
        }
        let changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            continuation.finish()
        }
        let stop: @Sendable () -> Void = {
            NotificationCenter.default.removeObserver(changed)
            input.removeTap(onBus: 0)
            engine.stop()
            continuation.finish()
        }
        do { try engine.start() } catch { stop(); throw Failure("microphone") }
        return Ear.Audio(stream: stream, stop: stop)
    }

    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames) + 64) else { return nil }
        var given = false
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : buffer
        }
        return output.frameLength > 0 ? output : nil
    }

    private static func loudness(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        let power = (0..<count).reduce(Float(0)) { $0 + samples[$1] * samples[$1] } / Float(count)
        // -50 dB is a quiet room and -15 dB is close speech.
        return min(1, max(0, (10 * log10(power + 1e-9) + 50) / 35))
    }
}
