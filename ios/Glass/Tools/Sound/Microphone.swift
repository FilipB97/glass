import AVFoundation
import Synchronization

/// What this device's sound is for right now, and how iOS is told.
nonisolated struct SoundUse: Equatable, Sendable {
    /// The computer is heard here, or seen in a picture of its own.
    var playing = false
    var microphone = false
    /// The Lock Screen's controls belong to one app at a time: anything else that plays here stops.
    var alone = false
    /// Words are being spoken for this device to write (Tools/Dictation).
    var dictation = false

    var category: AVAudioSession.Category { microphone || dictation ? .playAndRecord : .playback }
    var mode: AVAudioSession.Mode { microphone ? .voiceChat : .default }
    var options: AVAudioSession.CategoryOptions {
        // Whatever else plays here is turned down for the voice. Headphones stay as they are, with
        // this device's own microphone: switching them over takes longer than a short sentence.
        if dictation, !microphone { return [.duckOthers, .defaultToSpeaker, .allowBluetoothA2DP] }
        // Otherwise along with whatever this device is playing itself.
        var o: AVAudioSession.CategoryOptions = alone && !microphone ? [] : .mixWithOthers
        // The loudspeaker, not the earpiece, when nothing is plugged in.
        if microphone { o.formUnion([.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]) }
        return o
    }

    func apply() throws {
        let audio = AVAudioSession.sharedInstance()
        guard playing || microphone || dictation else { return try audio.setActive(false, options: .notifyOthersOnDeactivation) }
        try audio.setCategory(category, mode: mode, options: options)
        // Its start and end are felt, which iOS keeps quiet while anything records.
        if dictation { try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true) }
        try audio.setActive(true)
    }
}

/// Which session hears the microphone. 0: none, while it's muted or there's no connection.
nonisolated final class MicGate: Sendable {
    let to = Atomic<Int64>(0)
}

/// Sound at any rate, as the 5 ms packets of 48 kHz mono the computer takes (as in
/// web/mic-worklet.js). Used by one thread at a time.
nonisolated final class MicPackets: @unchecked Sendable {
    static let size = 240
    private let step: Double
    private let send: @Sendable (UInt32, UnsafePointer<Int16>) -> Void
    /// Where the next sample is read, in the block that's coming; -1 is the last one's end.
    private var at = 0.0
    private var before: Float = 0
    private var packet = [Int16](repeating: 0, count: size)
    private var filled = 0
    private var seq: UInt32 = 0

    init(rate: Double, send: @escaping @Sendable (UInt32, UnsafePointer<Int16>) -> Void) {
        step = rate / 48_000
        self.send = send
    }

    func add(_ count: Int, _ sample: (Int) -> Float) {
        guard count > 0 else { return }
        while at < Double(count - 1) {
            let i = Int(at.rounded(.down)), f = Float(at - at.rounded(.down))
            let a = i < 0 ? before : sample(i)
            let s = a + (sample(i + 1) - a) * f
            packet[filled] = Int16(max(-1, min(1, s)) * 32767)
            filled += 1
            if filled == Self.size {
                packet.withUnsafeBufferPointer { send(seq, $0.baseAddress!) }
                seq &+= 1
                filled = 0
            }
            at += step
        }
        at -= Double(count)
        before = sample(count - 1)
    }

    /// What the microphone gave: its channels, evened out.
    func add(_ list: UnsafePointer<AudioBufferList>, _ frames: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let left = first.mData?.assumingMemoryBound(to: Float.self) else { return }
        let count = min(frames, Int(first.mDataByteSize) / MemoryLayout<Float>.size / max(1, Int(first.mNumberChannels)))
        if first.mNumberChannels == 2 {
            add(count) { (left[$0 * 2] + left[$0 * 2 + 1]) / 2 }
        } else if first.mNumberChannels == 1, buffers.count == 2, let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
            add(count) { (left[$0] + right[$0]) / 2 }
        } else {
            let stride = max(1, Int(first.mNumberChannels))
            add(count) { left[$0 * stride] }
        }
    }
}

/// This device's microphone, with what its speakers play taken out. Off the main thread:
/// starting it takes a moment.
actor Microphone {
    nonisolated let gate = MicGate()
    /// Dictation, which hears it here instead.
    nonisolated let ear = EarSlot()
    private var engine: AVAudioEngine?
    private var tone: Task<Void, Never>?

    static func allowed() async -> Bool {
        #if DEBUG
        if fake { return true }
        #endif
        return await AVAudioApplication.requestRecordPermission()
    }

    func start(_ use: SoundUse) throws {
        stop()
        let gate = gate, ear = ear
        let send: @Sendable (UInt32, UnsafePointer<Int16>) -> Void = { seq, samples in
            ear.take(samples, MicPackets.size)
            let id = gate.to.load(ordering: .relaxed)
            if id != 0 { glass_mic(id, seq, samples, MicPackets.size) }
        }
        #if DEBUG
        if Self.fake {
            try? use.apply()
            return hum(MicPackets(rate: 48_000, send: send))
        }
        #endif
        try use.apply()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // (For dictation the computer is quiet: there's no echo, and it starts sooner without.)
        if use.microphone {
            try input.setVoiceProcessingEnabled(true)
            // The computer's sound is what's listened to: it isn't turned down for the voice.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Problem("There’s no microphone to use.") }
        let packets = MicPackets(rate: format.sampleRate, send: send)
        // A sink gets each few milliseconds as they come; a tap would wait for a tenth of a second.
        let sink = AVAudioSinkNode { _, frames, list in
            packets.add(list, Int(frames))
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        // The unit that takes the echo out has a speaker side, which has to run too.
        _ = engine.mainMixerNode
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    /// iOS stopped it: another microphone was plugged in, say.
    var stopped: Bool { engine.map { !$0.isRunning } ?? false }

    func stop() {
        tone?.cancel()
        tone = nil
        engine?.stop()
        engine = nil
    }

    /// Off, and iOS told what this device's sound is for now.
    func stop(then use: SoundUse) {
        stop()
        try? use.apply()
    }

    #if DEBUG
    /// `-GlassMic tone`: a hum instead of the microphone, so tests need neither one nor a yes to it.
    nonisolated static var fake: Bool { UserDefaults.standard.string(forKey: "GlassMic") == "tone" }

    private func hum(_ packets: MicPackets) {
        tone = Task {
            var n = 0
            while !Task.isCancelled {
                let from = n
                packets.add(960) { Float(sin(Double(from + $0) * 2 * .pi * 440 / 48_000) * 0.2) }
                n += 960
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }
    #endif
}
