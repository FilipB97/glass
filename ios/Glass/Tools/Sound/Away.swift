import Foundation

/// The app is away, and whether the session was cut meanwhile: iOS may put the whole app to
/// sleep, and the computer doesn't wait.
nonisolated struct Away {
    private(set) var since: Date?
    /// Its sound or its picture went on.
    var stayed = false
    private var heard = Date.distantPast
    /// The longest it heard nothing at all, not even that nothing changed.
    private var quiet = 0.0

    mutating func went(_ now: Date = .now) { (since, stayed, heard, quiet) = (now, false, now, 0) }

    mutating func news(_ now: Date = .now) {
        guard since != nil else { return }
        quiet = max(quiet, now.timeIntervalSince(heard))
        heard = now
    }

    /// Back again: too long asleep to go on with the same connection?
    mutating func back(_ now: Date = .now, limit: Double) -> Bool {
        guard let gone = since else { return false }
        since = nil
        return (stayed ? max(quiet, now.timeIntervalSince(heard)) : now.timeIntervalSince(gone)) > limit
    }
}
