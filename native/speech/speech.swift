// Understanding speech with what's built into macOS 26 (`SpeechAnalyzer`, Swift only), for
// speech.rs. Everything stays on this Mac: macOS downloads a language's files once.
//
// Built into `glass` by crates/glass-host/build.rs. Older Macs load it too, and are told no.

import AVFoundation
import CoreMedia
import Foundation
import Speech

/// `kind`: 0 what was heard so far, 1 a language's download (0...1), 2 finished, 3 failed (`text`:
/// why). After 2 or 3 `context` isn't used again; one of them always comes, once.
public typealias Tell = @convention(c) (_ context: UnsafeMutableRawPointer, _ kind: Int32, _ text: UnsafePointer<CChar>, _ progress: Double) -> Void

private struct Listener: @unchecked Sendable {
    let context: UnsafeMutableRawPointer
    let tell: Tell
    func callAsFunction(_ kind: Int32, _ text: String = "", _ progress: Double = 0) { text.withCString { tell(context, kind, $0, progress) } }
}

private struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

@_cdecl("glass_speech_supported")
public func supported() -> Bool {
    if #available(macOS 26, *) { return SpeechTranscriber.isAvailable || dictates }
    return false
}

/// The Macs that can't do it name no languages at all.
@available(macOS 26, *)
private let dictates: Bool = {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var any = false
    Task.detached {
        any = !(await DictationTranscriber.supportedLocales).isEmpty
        done.signal()
    }
    return done.wait(timeout: .now() + 5) == .success && any
}()

/// Gets a language ready, downloading it the first time.
@_cdecl("glass_speech_prepare")
public func prepare(_ language: UnsafePointer<CChar>, _ words: UnsafePointer<CChar>, _ context: UnsafeMutableRawPointer, _ tell: @escaping Tell) {
    let (want, say) = (Want(language, words), Listener(context: context, tell: tell))
    guard #available(macOS 26, *) else { return say(3, "It needs macOS 26 or newer.") }
    Task.detached {
        do {
            _ = try await Ready(want) { say(1, "", $0) }
            say(2)
        } catch { say(3, error.localizedDescription) }
    }
}

/// Begins to listen. The answer is given to `sound`, `finish` and `cancel`, and once to `release`.
@_cdecl("glass_speech_start")
public func start(_ language: UnsafePointer<CChar>, _ words: UnsafePointer<CChar>, _ context: UnsafeMutableRawPointer, _ tell: @escaping Tell) -> UnsafeMutableRawPointer? {
    let (want, say) = (Want(language, words), Listener(context: context, tell: tell))
    guard #available(macOS 26, *) else {
        say(3, "It needs macOS 26 or newer.")
        return nil
    }
    return Unmanaged.passRetained(Listening(want, say)).toOpaque()
}

/// 16 kHz mono.
@_cdecl("glass_speech_sound")
public func sound(_ listening: UnsafeMutableRawPointer, _ samples: UnsafePointer<Int16>, _ count: Int) {
    guard #available(macOS 26, *), let b = AVAudioPCMBuffer(pcmFormat: Shape.from, frameCapacity: AVAudioFrameCount(count)) else { return }
    b.frameLength = AVAudioFrameCount(count)
    b.int16ChannelData![0].update(from: samples, count: count)
    get(listening).feed.yield(Sound(buffer: b))
}

/// That was all: the last words are still to come.
@_cdecl("glass_speech_finish")
public func finish(_ listening: UnsafeMutableRawPointer) {
    if #available(macOS 26, *) { get(listening).feed.finish() }
}

@_cdecl("glass_speech_cancel")
public func cancel(_ listening: UnsafeMutableRawPointer) {
    if #available(macOS 26, *) { get(listening).work?.cancel() }
}

@_cdecl("glass_speech_release")
public func release(_ listening: UnsafeMutableRawPointer) {
    if #available(macOS 26, *) { Unmanaged<Listening>.fromOpaque(listening).release() }
}

@available(macOS 26, *)
private func get(_ p: UnsafeMutableRawPointer) -> Listening { Unmanaged<Listening>.fromOpaque(p).takeUnretainedValue() }

private struct Want: Sendable {
    var language: String
    /// Names and the like it should know.
    var words: [String]
    init(_ language: UnsafePointer<CChar>, _ words: UnsafePointer<CChar>) {
        self.language = String(cString: language)
        self.words = String(cString: words).split(separator: "\n").prefix(100).map(String.init)
    }
}

private struct Sound: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

/// An analyzer that knows its language and is about to listen.
@available(macOS 26, *)
private struct Ready {
    /// `SpeechTranscriber` is the better one. `DictationTranscriber` knows more languages and
    /// older Macs, and it's the only one that takes words it should know.
    enum Module {
        case speech(SpeechTranscriber), dictation(DictationTranscriber)
        var any: any SpeechModule {
            switch self {
            case .speech(let m): m
            case .dictation(let m): m
            }
        }
    }
    let module: Module
    let analyzer: SpeechAnalyzer
    let format: AVAudioFormat

    init(_ want: Want, _ progress: @escaping @Sendable (Double) -> Void) async throws {
        module = try await Self.module(want)
        if await AssetInventory.status(forModules: [module.any]) < .installed { try await Self.install(module, progress) }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module.any], considering: Shape.from) else {
            throw Problem("That Mac can’t understand speech.")
        }
        self.format = format
        analyzer = SpeechAnalyzer(modules: [module.any], options: .init(priority: .userInitiated, modelRetention: .lingering))
        if !want.words.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = want.words
            try await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)
    }

    private static func module(_ want: Want) async throws -> Module {
        let locale = Locale(identifier: want.language)
        if want.words.isEmpty, SpeechTranscriber.isAvailable, let l = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return .speech(SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: []))
        }
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw Problem("That Mac doesn’t know \(Locale(identifier: "en").localizedString(forIdentifier: want.language) ?? want.language).")
        }
        return .dictation(DictationTranscriber(locale: l, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: []))
    }

    private static func install(_ module: Module, _ progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module.any]) else { return }
        progress(0)
        let watched = request.progress
        let telling = Task {
            while !Task.isCancelled {
                progress(watched.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { telling.cancel() }
        try await withTaskCancellationHandler { try await request.downloadAndInstall() } onCancel: { watched.cancel() }
    }
}

@available(macOS 26, *)
private final class Listening: @unchecked Sendable {
    let feed: AsyncStream<Sound>.Continuation
    private(set) var work: Task<Void, Never>?

    init(_ want: Want, _ say: Listener) {
        let (sound, feed) = AsyncStream.makeStream(of: Sound.self)
        self.feed = feed
        // (Not `self` in here: it ends on its own.)
        work = Task.detached {
            do {
                try await Self.run(want, sound, say)
                say(2)
            } catch { say(3, Task.isCancelled ? "cancelled" : error.localizedDescription) }
        }
    }

    private static func run(_ want: Want, _ sound: AsyncStream<Sound>, _ say: Listener) async throws {
        let ready = try await Ready(want) { say(1, "", $0) }
        let analyzer = ready.analyzer
        let reading = Task {
            // What's settled, and what may still change.
            var (sure, maybe) = ("", "")
            func add(_ text: AttributedString, _ settled: Bool) {
                maybe = settled ? "" : String(text.characters)
                if settled { sure += String(text.characters) }
                say(0, sure + maybe)
            }
            switch ready.module {
            case .speech(let m): for try await r in m.results { add(r.text, r.isFinal) }
            case .dictation(let m): for try await r in m.results { add(r.text, r.isFinal) }
            }
        }
        do {
            let (input, give) = AsyncStream.makeStream(of: AnalyzerInput.self)
            try await analyzer.start(inputSequence: input)
            let shape = Shape(ready.format)
            for await s in sound { if let b = shape.made(s.buffer) { give.yield(AnalyzerInput(buffer: b)) } }
            if let b = shape.rest() { give.yield(AnalyzerInput(buffer: b)) }
            give.finish()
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

/// The sound as it comes, in the shape the analyzer takes.
private final class Shape {
    static let from = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private let to: AVAudioFormat
    private let converter: AVAudioConverter?

    init(_ to: AVAudioFormat) {
        self.to = to
        converter = to == Self.from ? nil : AVAudioConverter(from: Self.from, to: to)
        // Nothing waits for more to come.
        converter?.primeMethod = .none
    }

    func made(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? { converter == nil ? b : convert(b, end: false) }
    /// What the converter still held back.
    func rest() -> AVAudioPCMBuffer? { converter == nil ? nil : convert(nil, end: true) }

    private func convert(_ b: AVAudioPCMBuffer?, end: Bool) -> AVAudioPCMBuffer? {
        let room = AVAudioFrameCount(Double(b?.frameLength ?? 480) * to.sampleRate / Self.from.sampleRate) + 256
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
