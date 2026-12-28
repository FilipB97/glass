import AVKit
import Observation
import Synchronization

/// The computer's screen in a small window over other apps: the same layer, lent to iOS.
@Observable
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// It's there, or about to be.
    private(set) var showing = false
    /// Its own pause button: nothing comes until it's pressed again.
    @ObservationIgnored private(set) var paused = false
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var possible: NSKeyValueObservation?
    @ObservationIgnored private lazy var answers = Answers { [weak self] in self?.answered($0) }
    @ObservationIgnored private var sizing: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?

    /// It came, went or paused.
    @ObservationIgnored var changed: () -> Void = {}
    /// How large it is, in pixels; nil: gone.
    @ObservationIgnored var sized: (CGSize?) -> Void = { _ in }
    @ObservationIgnored var failed: () -> Void = {}
    /// iOS took the request, and shows nothing yet.
    @ObservationIgnored var held: () -> Void = {}

    /// Ready to come up by itself when the app is left, or not.
    func ready(_ layer: AVSampleBufferDisplayLayer, itself: Bool) {
        guard Self.supported, itself || controller != nil else { return }
        make(layer).canStartPictureInPictureAutomaticallyFromInline = itself
    }

    private func make(_ layer: AVSampleBufferDisplayLayer) -> AVPictureInPictureController {
        if let controller { return controller }
        let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: answers))
        c.delegate = self
        // It's live: there's nowhere to skip to.
        c.requiresLinearPlayback = true
        controller = c
        return c
    }

    func start(_ layer: AVSampleBufferDisplayLayer) {
        let c = make(layer)
        guard !c.isPictureInPicturePossible else { return begin(c) }
        // A new one takes a moment until it can.
        possible = c.observe(\.isPictureInPicturePossible) { [weak self] _, _ in
            Task { @MainActor in self?.nowPossible() }
        }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            possible = nil
            failed()
        }
    }

    private func nowPossible() {
        guard possible != nil, let controller, controller.isPictureInPicturePossible else { return }
        possible = nil
        begin(controller)
    }

    private func begin(_ c: AVPictureInPictureController) {
        c.startPictureInPicture()
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, !showing else { return }
            held()
        }
    }

    func stop() { controller?.stopPictureInPicture() }

    /// The session is over.
    func leave() {
        waiting?.cancel()
        possible = nil
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        stop()
        gone()
        controller = nil
    }

    private func gone() {
        sizing?.cancel()
        guard showing else { return }
        (showing, paused) = (false, false)
        answers.paused.store(false, ordering: .relaxed)
        sized(nil)
        changed()
    }

    private func answered(_ what: Answers.What) {
        guard showing else { return }
        switch what {
        case .play(let on):
            paused = !on
            controller?.invalidatePlaybackState()
            changed()
        case .size(let size):
            // It's being pinched: once it has settled.
            sizing?.cancel()
            sizing = Task {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled, showing { sized(size) }
            }
        }
    }

    // MARK: From iOS

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        waiting?.cancel()
        showing = true
        changed()
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error) {
        print("glass: picture in picture: \(error)")
        waiting?.cancel()
        gone()
        failed()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) { gone() }
    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) { done(true) }

    /// What the window asks about the picture, on whatever thread it likes.
    nonisolated final class Answers: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate {
        enum What: Sendable { case play(Bool), size(CGSize) }
        let paused = Atomic<Bool>(false)
        private let say: @MainActor (What) -> Void

        init(_ say: @escaping @MainActor (What) -> Void) { self.say = say }

        func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
            paused.store(!playing, ordering: .relaxed)
            Task { @MainActor [say] in say(.play(playing)) }
        }
        /// Live: no beginning and no end.
        func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
            CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
        func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { paused.load(ordering: .relaxed) }
        func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {
            let size = CGSize(width: Int(size.width), height: Int(size.height))
            Task { @MainActor [say] in say(.size(size)) }
        }
        func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval by: CMTime) async {}
    }
}
