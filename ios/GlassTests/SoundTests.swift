import AVFoundation
import Testing
import UIKit
@testable import Glass

@MainActor struct SoundTests {
    private nonisolated final class Got: @unchecked Sendable { var packets: [(seq: UInt32, samples: [Int16])] = [] }

    private func packets(_ rate: Double, _ got: Got) -> MicPackets {
        MicPackets(rate: rate) { seq, p in got.packets.append((seq, Array(UnsafeBufferPointer(start: p, count: MicPackets.size)))) }
    }

    @Test func theMicrophonesPacketsAreFiveMillisecondsAtAnyRate() {
        for rate in [16_000.0, 24_000, 44_100, 48_000] {
            let got = Got()
            let p = packets(rate, got)
            // A second, in uneven blocks as iOS gives them.
            var left = Int(rate), n = 0
            while left > 0 {
                let block = min(left, 127 + n % 5 * 100)
                p.add(block) { _ in 0.5 }
                left -= block
                n += 1
            }
            #expect((199...200).contains(got.packets.count), "\(rate): \(got.packets.count)")
            #expect(got.packets.map(\.seq) == (0..<UInt32(got.packets.count)).map { $0 })
            #expect(got.packets.dropFirst().allSatisfy { $0.samples.allSatisfy { $0 == 16383 } })
        }
    }

    @Test func theMicrophonesSoundIsWhole() {
        let got = Got()
        let p = packets(24_000, got)
        // A slope across blocks stays a slope: nothing lost or doubled where they meet.
        for b in 0..<20 { p.add(100) { Float(b * 100 + $0) / 4000 } }
        let all = got.packets.flatMap(\.samples).map(Int.init)
        #expect(zip(all, all.dropFirst()).allSatisfy { (3...5).contains($1 - $0) })
        // Too loud is as loud as it goes, not the other way round.
        let loud = Got()
        packets(48_000, loud).add(500) { _ in 3 }
        #expect(loud.packets.first?.samples.max() == 32767)
    }

    @Test func whatTheComputerIsTold() {
        let call = SoundTools.Use.call(since: .now)
        func told(_ a: SoundTools.Use, _ b: SoundTools.Use) -> [String] { SoundTools.words(a, b).map { "\($0.t) \($0.on)" } }
        #expect(told(.off, .apps) == ["mic true"])
        #expect(told(.apps, call) == ["mic false", "voice true"])
        #expect(told(call, .off) == ["voice false"])
        #expect(told(.off, .off) == [])
        // A connection that came back is told again.
        #expect(told(.off, call) == ["voice true"])
    }

    @Test func whatTheSoundIsFor() {
        var use = SoundUse(playing: true)
        #expect(use.category == .playback)
        #expect(use.options == .mixWithOthers)
        use.alone = true
        #expect(use.options == [])
        use.microphone = true
        #expect(use.category == .playAndRecord)
        #expect(use.mode == .voiceChat)
        #expect(use.options.isSuperset(of: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]))
    }

    @Test func comingBack() {
        let t = Date(timeIntervalSince1970: 1000)
        // Nothing went on: as long as it was away.
        var a = Away()
        a.went(t)
        let cut1 = a.back(t + 5, limit: 8)
        #expect(!cut1)
        a.went(t)
        let cut2 = a.back(t + 9, limit: 8)
        #expect(cut2)
        let cut3 = a.back(t + 90, limit: 8)
        #expect(!cut3, "wasn't away")
        // Its sound went on: only if iOS put the app to sleep meanwhile.
        a.went(t)
        a.stayed = true
        for s in 1...60 { a.news(t + Double(s)) }
        let cut4 = a.back(t + 61, limit: 8)
        #expect(!cut4)
        a.went(t)
        a.stayed = true
        a.news(t + 1)
        a.news(t + 30)
        let cut5 = a.back(t + 31, limit: 8)
        #expect(cut5, "news that came on waking doesn't hide the sleep")
    }

    @Test func whereATrackIs() throws {
        let m = ToolMessage(t: "nowPlaying", json: #"{"title":"Gravity","artist":"John Mayer","playing":true,"rate":1,"duration":245.0,"elapsed":12.0,"at":1000000,"artworkId":"x"}"#)
        let n = try #require(m.read(NowPlaying.self))
        #expect(n.position(Date(timeIntervalSince1970: 1010)) == 22)
        #expect(n.position(Date(timeIntervalSince1970: 9000)) == 245)
        // Its clock is ahead of this one.
        #expect(n.position(Date(timeIntervalSince1970: 900)) == 12)
        let paused = n.after("pause", nil, Date(timeIntervalSince1970: 1010))
        #expect(!paused.isPlaying)
        #expect(paused.position(Date(timeIntervalSince1970: 2000)) == 22)
        #expect(n.after("seek", 100, Date(timeIntervalSince1970: 1010)).position(Date(timeIntervalSince1970: 1011)) == 101)
        #expect(NowPlaying(artist: "Someone").name == "Someone")
        #expect(NowPlaying(artist: "Someone").by == nil)
    }

    @Test func aTracksPictureStaysUntilAnotherTrack() {
        let p = Player()
        let art = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        p.take(NowPlaying(title: "A", artworkId: "1"), art)
        p.take(NowPlaying(title: "A", playing: true, artworkId: "1"), nil)
        #expect(p.picture != nil)
        p.take(NowPlaying(title: "B", artworkId: "2"), nil)
        #expect(p.picture == nil)
        p.take(NowPlaying(artworkId: ""), nil)
        #expect(p.now == nil)
    }

    @Test func corners() {
        let room = CGSize(width: 300, height: 200)
        #expect(Corner.topTrailing.thrown(CGSize(width: -200, height: 10), in: room) == .topLeading)
        #expect(Corner.topTrailing.thrown(CGSize(width: -20, height: 150), in: room) == .bottomTrailing)
        #expect(Corner.bottomLeading.thrown(CGSize(width: 250, height: -150), in: room) == .topTrailing)
        #expect(Corner.topLeading.thrown(CGSize(width: -200, height: -200), in: room) == .topLeading)
    }
}
