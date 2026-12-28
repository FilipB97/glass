import AVFoundation
import Observation
import Synchronization

/// What to listen for.
nonisolated struct SpeechWant: Equatable, Sendable {
    /// As in "en-US".
    var language: String
    /// Names and commands it may not know.
    var words: [String] = []
}

/// The words so far.
nonisolated struct Heard: Equatable, Sendable {
    /// These stay as they are.
    var settled = ""
    /// These may still turn into others.
    var tentative = ""
    var all: String { join(settled, tentative) }

    mutating func add(_ text: String, final: Bool) {
        if final { (settled, tentative) = (join(settled, text), "") } else { tentative = text }
    }
    private func join(_ a: String, _ b: String) -> String { a + Spoken.after(a.last, b) }
}

/// A bit of what the microphone gave: 48 kHz, one channel.
nonisolated struct Sound: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
    /// Whoever takes it has it to themselves.
    let buffer: AVAudioPCMBuffer

    init?(_ samples: [Int16]) {
        guard !samples.isEmpty, let b = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)), let to = b.int16ChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { to.update(from: $0.baseAddress!, count: $0.count) }
        b.frameLength = AVAudioFrameCount(samples.count)
        buffer = b
    }
}

/// Makes words of sound, on this device. Another engine only has to do this.
nonisolated protocol SpeechEngine: Sendable {
    /// The languages it knows, as in "en-US".
    func languages() async -> [String]
    /// Ready to start at once from here on. `progress`: only while something's downloaded for it.
    func prepare(_ want: SpeechWant, progress: @escaping @Sendable (Double) -> Void) async throws
    /// The words as they come. Once the sound ends, what's left settles, and then this ends.
    func hear(_ want: SpeechWant, _ sound: AsyncStream<Sound>) -> AsyncThrowingStream<Heard, any Error>
}

/// The engine, and whether it's ready for what's wanted.
@Observable
final class Speech {
    static let shared: Speech = {
        #if DEBUG
        if let said = Debug.argument("GlassSpeech") { return Speech(FakeSpeech(said.components(separatedBy: "|"))) }
        #endif
        return Speech(AppleSpeech())
    }()

    enum State: Equatable {
        case unknown, ready
        /// The language is on its way: 0 to 1.
        case getting(Double)
        case failed(String)
    }
    private(set) var state = State.unknown
    let engine: any SpeechEngine
    @ObservationIgnored private(set) var want: SpeechWant?
    @ObservationIgnored private var preparing: Task<Void, Never>?

    init(_ engine: any SpeechEngine) { self.engine = engine }

    func prepare(_ to: SpeechWant) {
        if want == to, preparing != nil || state == .ready { return }
        preparing?.cancel()
        want = to
        state = .unknown
        preparing = Task { [engine] in
            var end = State.ready
            do {
                try await engine.prepare(to) { done in Task { @MainActor in self.got(done, to) } }
            } catch {
                end = .failed((error as? Problem)?.text ?? "Couldn’t get \(Self.name(to.language)) for dictation. Check the connection and try again.")
                print("glass: dictation: \(error)")
            }
            guard !Task.isCancelled, want == to else { return }
            preparing = nil
            state = end
        }
    }

    /// It didn't work out: once more.
    func again() {
        guard case .failed = state, let want else { return }
        state = .unknown
        self.want = nil
        prepare(want)
    }

    private func got(_ done: Double, _ to: SpeechWant) {
        guard want == to, preparing != nil else { return }
        // Whole percents: no more is shown.
        let next = State.getting((done * 100).rounded(.down) / 100)
        if next != state { state = next }
    }

    static func name(_ language: String) -> String {
        Locale.current.localizedString(forIdentifier: language) ?? language
    }
}

/// How loud it is now, for whoever draws it.
nonisolated final class Meter: Sendable {
    private let now = Atomic<UInt32>(0)
    /// 0 to 1.
    var level: Float { Float(bitPattern: now.load(ordering: .relaxed)) }

    func add(_ samples: UnsafeBufferPointer<Int16>) {
        guard !samples.isEmpty else { return }
        var sum: Float = 0
        for s in samples { let f = Float(s) / 32768; sum += f * f }
        let db = 10 * log10(max(1e-9, sum / Float(samples.count)))
        // From a quiet room to a loud voice. Up at once, down gently.
        let to = max(0, min(1, (db + 52) / 40))
        now.store(max(to, level * 0.96).bitPattern, ordering: .relaxed)
    }
    func rest() { now.store(0, ordering: .relaxed) }
}

/// Takes what the microphone gives for one dictation, on the microphone's thread.
nonisolated final class Ear: Sendable {
    /// 40 ms at a time: soon enough for words to follow the voice.
    private static let size = 1920
    let sound: AsyncStream<Sound>
    private let out: AsyncStream<Sound>.Continuation
    private let meter: Meter
    private let kept = Mutex<[Int16]?>([])

    init(_ meter: Meter) {
        self.meter = meter
        (sound, out) = AsyncStream.makeStream(of: Sound.self)
    }

    func take(_ samples: UnsafePointer<Int16>, _ count: Int) {
        let new = UnsafeBufferPointer(start: samples, count: count)
        let full = kept.withLock { kept -> [Int16]? in
            guard kept != nil else { return nil }
            meter.add(new)
            kept!.append(contentsOf: new)
            guard kept!.count >= Self.size else { return nil }
            defer { kept = [] }
            return kept
        }
        if let full, let s = Sound(full) { out.yield(s) }
    }

    /// Nothing after this is heard.
    func finish() {
        let last = kept.withLock { kept in defer { kept = nil }; return kept }
        if let last, let s = Sound(last) { out.yield(s) }
        out.finish()
        meter.rest()
    }
}

/// Whoever listens to the microphone right now, if anyone.
nonisolated final class EarSlot: Sendable {
    private let ear = Mutex<Ear?>(nil)
    func set(_ to: Ear?) { ear.withLock { $0 = to } }
    func take(_ samples: UnsafePointer<Int16>, _ count: Int) { ear.withLock { $0 }?.take(samples, count) }
}

#if DEBUG
/// `-GlassSpeech "One thing.|Another."`: says these one after the other, whatever is heard; a
/// word for each fifth of a second. For tests, together with `-GlassMic tone`.
nonisolated final class FakeSpeech: SpeechEngine {
    private let lines: [String]
    private let next = Atomic<Int>(0)

    init(_ lines: [String]) { self.lines = lines }

    func languages() async -> [String] { ["de-DE", "en-GB", "en-US", "fr-FR", "ja-JP", "pt-BR"] }
    func prepare(_ want: SpeechWant, progress: @escaping @Sendable (Double) -> Void) async throws {}

    func hear(_ want: SpeechWant, _ sound: AsyncStream<Sound>) -> AsyncThrowingStream<Heard, any Error> {
        let (out, say) = AsyncThrowingStream.makeStream(of: Heard.self, throwing: (any Error).self)
        let line = lines[next.wrappingAdd(1, ordering: .relaxed).oldValue % lines.count]
        let work = Task {
            let words = line.split(separator: " ", omittingEmptySubsequences: false)
            var n = 0
            for await _ in sound {
                n += 1
                if n % 5 == 0 { say.yield(Heard(settled: "", tentative: words.prefix(n / 5).joined(separator: " "))) }
            }
            if n > 0 { say.yield(Heard(settled: line)) }
            say.finish()
        }
        say.onTermination = { _ in work.cancel() }
        return out
    }
}
#endif
