import AVFoundation
import CoreMedia
import Speech

/// Apple's own, on this device: `SpeechAnalyzer`. The one for the next dictation is always made
/// ready beforehand, so it starts at once.
actor AppleSpeech: SpeechEngine {
    /// `SpeechTranscriber` is the better one. `DictationTranscriber` knows more languages and older
    /// devices, and it's the only one that takes words it should know.
    private enum Module {
        case speech(SpeechTranscriber), dictation(DictationTranscriber)
        var any: any SpeechModule {
            switch self {
            case .speech(let m): m
            case .dictation(let m): m
            }
        }
    }
    private struct Ready {
        var want: SpeechWant
        var module: Module
        var analyzer: SpeechAnalyzer
        var format: AVAudioFormat
    }
    /// It takes no more than these.
    static let mostWords = 100

    private var spare: Ready?

    nonisolated func languages() async -> [String] {
        let better = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : []
        return Array(Set((better + (await DictationTranscriber.supportedLocales)).map { $0.identifier(.bcp47) })).sorted()
    }

    func prepare(_ want: SpeechWant, progress: @escaping @Sendable (Double) -> Void) async throws {
        if spare?.want == want { return }
        spare = nil
        let made = try await make(want, progress)
        try Task.checkCancellation()
        spare = made
    }

    private func module(_ want: SpeechWant) async throws -> Module {
        let locale = Locale(identifier: want.language)
        if want.words.isEmpty, SpeechTranscriber.isAvailable, let l = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return .speech(SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: []))
        }
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw Problem("Dictation doesn’t know \(Locale.current.localizedString(forIdentifier: want.language) ?? want.language) on this device. Choose another language.")
        }
        return .dictation(DictationTranscriber(locale: l, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: []))
    }

    private func make(_ want: SpeechWant, _ progress: (@Sendable (Double) -> Void)?) async throws -> Ready {
        let module = try await module(want)
        if await AssetInventory.status(forModules: [module.any]) < .installed {
            guard let progress else { throw Problem("The language isn’t on this device yet.") }
            try await install(module, progress)
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.any], considering: Sound.format) else {
            throw Problem("Dictation isn’t available on this device.")
        }
        let analyzer = SpeechAnalyzer(modules: [module.any], options: .init(priority: .userInitiated, modelRetention: .lingering))
        if !want.words.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(want.words.prefix(Self.mostWords))
            try await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)
        return Ready(want: want, module: module, analyzer: analyzer, format: format)
    }

    private func install(_ module: Module, _ progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module.any]) else { return }
        progress(0)
        let watched = request.progress
        let telling = Task {
            while !Task.isCancelled {
                progress(watched.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        defer { telling.cancel() }
        try await withTaskCancellationHandler { try await request.downloadAndInstall() } onCancel: { watched.cancel() }
    }

    nonisolated func hear(_ want: SpeechWant, _ sound: AsyncStream<Sound>) -> AsyncThrowingStream<Heard, any Error> {
        let (out, say) = AsyncThrowingStream.makeStream(of: Heard.self, throwing: (any Error).self)
        let work = Task {
            do {
                try await run(want, sound) { say.yield($0) }
                say.finish()
            } catch { say.finish(throwing: error) }
            // For the next one.
            Task { try? await self.prepare(want) { _ in } }
        }
        say.onTermination = { if case .cancelled = $0 { work.cancel() } }
        return out
    }

    private func take(_ want: SpeechWant) async throws -> Ready {
        if let ready = spare, ready.want == want {
            spare = nil
            return ready
        }
        return try await make(want, nil)
    }

    private func run(_ want: SpeechWant, _ sound: AsyncStream<Sound>, _ say: @escaping @Sendable (Heard) -> Void) async throws {
        let ready = try await take(want)
        let analyzer = ready.analyzer
        let reading = Task {
            var heard = Heard()
            switch ready.module {
            case .speech(let m): for try await r in m.results { heard.add(String(r.text.characters), final: r.isFinal); say(heard) }
            case .dictation(let m): for try await r in m.results { heard.add(String(r.text.characters), final: r.isFinal); say(heard) }
            }
        }
        do {
            let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: input)
            let shape = Shape(ready.format)
            for await s in sound { if let b = shape.made(s.buffer) { feed.yield(AnalyzerInput(buffer: b)) } }
            if let b = shape.rest() { feed.yield(AnalyzerInput(buffer: b)) }
            feed.finish()
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await reading.value
            } onCancel: { reading.cancel() }
        } catch {
            reading.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

/// The microphone's sound, in the shape the analyzer takes.
private nonisolated final class Shape {
    private let to: AVAudioFormat
    private let converter: AVAudioConverter?

    init(_ to: AVAudioFormat) {
        self.to = to
        converter = to == Sound.format ? nil : AVAudioConverter(from: Sound.format, to: to)
        // Nothing waits for more to come.
        converter?.primeMethod = .none
    }

    func made(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? { converter == nil ? b : convert(b, end: false) }
    /// What the converter still held back.
    func rest() -> AVAudioPCMBuffer? { converter == nil ? nil : convert(nil, end: true) }

    private func convert(_ b: AVAudioPCMBuffer?, end: Bool) -> AVAudioPCMBuffer? {
        let room = AVAudioFrameCount(Double(b?.frameLength ?? 480) * to.sampleRate / Sound.format.sampleRate) + 256
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: room) else { return nil }
        nonisolated(unsafe) var next = b
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            defer { next = nil }
            status.pointee = next != nil ? .haveData : end ? .endOfStream : .noDataNow
            return next
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}
