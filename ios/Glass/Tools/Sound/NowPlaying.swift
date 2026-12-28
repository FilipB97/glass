import MediaPlayer
import Observation
import UIKit

/// What the computer is playing, as it said (now_playing.rs).
nonisolated struct NowPlaying: Decodable, Equatable, Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var playing: Bool?
    var rate: Double?
    var duration: Double?
    var elapsed: Double?
    /// When it was at `elapsed`, in milliseconds since 1970; nil: when it came.
    var at: Double?
    /// Which picture goes with it; the picture itself comes only when it's another one.
    var artworkId: String?

    var isPlaying: Bool { playing ?? false }
    var name: String { title.flatMap { $0.isEmpty ? nil : $0 } ?? artist ?? "" }
    var by: String? { title?.isEmpty == false ? artist.flatMap { $0.isEmpty ? nil : $0 } : nil }

    /// How far it is now, if it says.
    func position(_ now: Date = .now) -> Double? {
        guard let elapsed else { return nil }
        let since = isPlaying ? max(0, now.timeIntervalSince1970 - (at ?? now.timeIntervalSince1970 * 1000) / 1000) * (rate.flatMap { $0 > 0 ? $0 : nil } ?? 1) : 0
        return max(0, min(duration.flatMap { $0 > 0 ? $0 : nil } ?? .infinity, elapsed + since))
    }

    /// As it will be once the computer did what it was asked: nobody waits to see a button change.
    func after(_ action: String, _ to: Double?, _ now: Date = .now) -> NowPlaying {
        var n = self
        n.elapsed = to ?? position(now)
        n.at = now.timeIntervalSince1970 * 1000
        if action == "play" || action == "pause" { n.playing = action == "play" }
        return n
    }
}

@Observable
final class Player {
    private(set) var now: NowPlaying?
    private(set) var picture: UIImage?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var heard = 0
    /// Something of it changed.
    @ObservationIgnored var changed: () -> Void = {}

    private nonisolated struct Said: Decodable, Sendable {
        struct Info: Decodable, Sendable { var artwork: Data? }
        var info: NowPlaying?
    }
    private nonisolated struct Drawn: Decodable, Sendable { var info: Said.Info? }

    func got(_ m: ToolMessage) {
        heard += 1
        // One after the other: a picture may be large, and what comes after it isn't.
        reading = Task { [before = reading] in
            await before?.value
            let (info, picture) = await Native.off { () -> (NowPlaying?, UIImage?) in
                let data = m.read(Drawn.self)?.info?.artwork
                return (m.read(Said.self)?.info, data.flatMap(UIImage.init(data:))?.preparingThumbnail(of: CGSize(width: 600, height: 600)))
            }
            guard !Task.isCancelled else { return }
            take(info, picture)
        }
    }

    func take(_ info: NowPlaying?, _ picture: UIImage?) {
        var info = info.flatMap { $0.name.isEmpty ? nil : $0 }
        if info?.at == nil { info?.at = Date.now.timeIntervalSince1970 * 1000 }
        if picture != nil || info?.artworkId != now?.artworkId || info == nil { self.picture = picture }
        now = info
        changed()
    }

    /// A new connection says what's playing within a few seconds, and nothing if nothing is.
    func connected() {
        let then = heard
        Task {
            try? await Task.sleep(for: .seconds(6))
            if heard == then { clear() }
        }
    }

    func clear() {
        reading?.cancel()
        reading = nil
        guard now != nil else { return }
        (now, picture) = (nil, nil)
        changed()
    }

    func did(_ action: String, _ to: Double?) {
        guard ["play", "pause", "seek"].contains(action), let was = now else { return }
        now = was.after(action, to)
        changed()
    }
}

/// The Lock Screen's and Control Centre's controls.
final class LockScreen {
    private var on = false
    private let act: (String, Double?) -> Void

    init(_ act: @escaping (String, Double?) -> Void) { self.act = act }

    /// Nil: nothing to show there, and the controls are whoever's were there before.
    func show(_ n: NowPlaying?, _ picture: UIImage?, computer: String, controls: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        guard let n else {
            guard on else { return }
            on = false
            center.nowPlayingInfo = nil
            for c in commands { c.command.removeTarget(nil); c.command.isEnabled = false }
            return
        }
        if !on {
            on = true
            for c in commands {
                let action = c.action
                c.command.addTarget { [weak self] event in
                    let to = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                    MainActor.assumeIsolated { self?.act(action, to) }
                    return .success
                }
            }
        }
        for c in commands { c.command.isEnabled = controls && (c.action != "seek" || (n.duration ?? 0) > 0) }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: n.name,
            MPMediaItemPropertyArtist: n.by ?? computer,
            MPNowPlayingInfoPropertyPlaybackRate: n.isPlaying ? n.rate.flatMap { $0 > 0 ? $0 : nil } ?? 1 : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let album = n.album, !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        if let d = n.duration, d > 0 { info[MPMediaItemPropertyPlaybackDuration] = d }
        if let at = n.position() { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = at }
        if let picture { info[MPMediaItemPropertyArtwork] = Self.artwork(picture) }
        center.nowPlayingInfo = info
    }

    private var commands: [(command: MPRemoteCommand, action: String)] {
        let c = MPRemoteCommandCenter.shared()
        return [(c.playCommand, "play"), (c.pauseCommand, "pause"), (c.togglePlayPauseCommand, "toggle"), (c.nextTrackCommand, "next"), (c.previousTrackCommand, "previous"), (c.changePlaybackPositionCommand, "seek")]
    }

    /// iOS asks for it on a thread of its own.
    private nonisolated static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
