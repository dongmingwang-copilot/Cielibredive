import AVFoundation
import Foundation
import Speech
import Testing
@testable import Cielibredive

@MainActor
@Suite struct LocalSpeechTests {
    @Test func normalizesFloatAndDoesNotDuplicateAudio() throws {
        let recording = Recording()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        recording.reset(keeping: format)
        func add(_ level: Float, count: Int) throws {
            for _ in 0..<count {
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
                buffer.frameLength = 4800
                for i in 0..<4800 { buffer.floatChannelData![0][i] = level * sin(Float(i) * 0.07) }
                recording.add(buffer)
            }
        }
        try add(0, count: 3)
        try add(0.1, count: 6)
        try add(0, count: 7)
        #expect(recording.takeSentence() == nil)
        try add(0.1, count: 4)
        try add(0, count: 12)
        let data = try #require(recording.takeSentence())
        #expect((80000...104000).contains(data.count))
        #expect(recording.takeSentence() == nil)
        #expect(abs(recording.now - 3.2) < 0.02)
    }

    @Test func localOnlyNeverNeedsAppleWords() async throws {
        var seen = [Ear.Event]()
        let ear = Ear(drafts: false, refine: { data in data.count > 32000 ? "打开 Excel" : nil }) { format, _ in
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            for n in 0..<20 {
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
                buffer.frameLength = 1600
                for i in 0..<1600 { buffer.int16ChannelData![0][i] = (2...7).contains(n) ? 5000 : 0 }
                continuation.yield(AnalyzerInput(buffer: buffer))
            }
            return Ear.Audio(stream: stream) { continuation.finish() }
        }
        ear.heard = { seen.append($0) }
        ear.start()
        defer { ear.stop() }
        for _ in 0..<100 where seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(seen == [.sentence("打开 Excel")])
    }

    /// Coughs are not a broken microphone, but a recognizer that gives nothing at all is.
    @Test(arguments: ["", nil])
    func onlyAFailingRecognizerEndsListening(noise: String?) async throws {
        var heard = [Ear.Event](), failure = "", count = 0
        let ear = Ear(drafts: false, refine: { _ in count += 1; return count < 5 ? noise : "静音" }) { format, _ in
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            for n in 0..<75 {
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
                buffer.frameLength = 1600
                for i in 0..<1600 { buffer.int16ChannelData![0][i] = (2...4).contains(n % 15) ? 5000 : 0 }
                continuation.yield(AnalyzerInput(buffer: buffer))
            }
            return Ear.Audio(stream: stream) { continuation.finish() }
        }
        ear.heard = { heard.append($0) }
        ear.failed = { failure = $0 }
        ear.start()
        defer { ear.stop() }
        for _ in 0..<200 where heard.isEmpty && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(heard == (noise == nil ? [] : [.sentence("静音")]) && failure == (noise == nil ? "microphone" : ""))
        guard noise != nil else { return }
        // The words stay long enough to be read, and then the bar listens again.
        #expect(ear.words == "静音" && ear.listening)
        try await Task.sleep(for: Ear.shown + .milliseconds(500))
        #expect(ear.words.isEmpty && ear.listening)
    }
}

extension LocalSpeechTests {
    /// Opt-in because this needs the paired synthetic fixtures and installed local weights.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CIELIBREDIVE_TEST_TTS"] == "1"))
    func pairedLocalFinals() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let backend = Transcriber(root: root)
        backend.start()
        defer { backend.stop() }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let ear = Ear(drafts: false, refine: { await backend.text(for: $0) }) { _, _ in
            Ear.Audio(stream: stream) { continuation.finish() }
        }
        var results: [String] = []
        var received: [ContinuousClock.Instant] = []
        ear.heard = { if case .sentence(let phrase) = $0 { received.append(.now); results.append(phrase.text) } }
        ear.start()
        defer { ear.stop() }
        let paced = ProcessInfo.processInfo.environment["CIELIBREDIVE_PACED"] == "1"
        for i in 0..<36 {
            let url = root.appendingPathComponent(".phase0/asr-local/synthetic-\(i).pcm")
            let data = try Data(contentsOf: url) + Data(count: 41600)
            let start = ContinuousClock.now
            let end = paced ? start + .seconds(Double(data.count - 41600) / 32000) : start
            for offset in stride(from: 0, to: data.count, by: 1600) {
                let count = min(data.count - offset, 1600)
                let part = try #require(AVAudioPCMBuffer(pcmFormat: Recording.format, frameCapacity: 800))
                part.frameLength = AVAudioFrameCount(count / 2)
                data.copyBytes(to: part.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: UInt8.self),
                               from: offset..<(offset + count))
                if paced { try await Task.sleep(until: start + .seconds(Double(offset + count) / 32000)) }
                continuation.yield(AnalyzerInput(buffer: part))
            }
            let deadline = end + .seconds(i == 0 ? 35 : 4)
            while results.count <= i && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(results.count == i + 1, "missing or duplicate synthetic phrase \(i)")
            print("Synthetic", i, received[i] - end, results[i])
        }
        try await Task.sleep(for: .seconds(1))
        #expect(results.count == 36)
        let selected = Transcriber.installed(at: root)?.lastPathComponent ?? "sense"
        #expect(backend.activeBackend == selected)
    }
}
