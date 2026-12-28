import Foundation
import Observation

/// How a computer is doing, as it says itself. What it can't tell is nil.
nonisolated struct ComputerStats: Codable, Equatable, Sendable {
    /// "Apple M1 Max".
    var chip: String?
    var cores: Int?
    /// "macOS 26.5".
    var system: String?
    /// 0...1, all cores together.
    var cpu: Double?
    /// Bytes, as are the next three.
    var memoryUsed: Int64?
    var memoryTotal: Int64?
    /// The disk the system is on.
    var diskFree: Int64?
    var diskTotal: Int64?
    /// Bytes a second.
    var down: Double?
    var up: Double?
    /// 0...1, nil without one.
    var battery: Double?
    /// On mains power.
    var plugged: Bool?
    /// Seconds since it started.
    var uptime: Int?
}

/// What the computers said about themselves in the last few minutes. Only in memory. A view
/// that shows any of it is drawn again when there's more.
enum Stats {
    struct Point: Identifiable {
        var id: Date { at }
        var at: Date
        var cpu: Double?
        var memory: Double?
    }

    private static let kept: TimeInterval = 600
    private static let book = Book()

    @Observable final class Book {
        var last: [String: (at: Date, stats: ComputerStats)] = [:]
        var points: [String: [Point]] = [:]
    }

    /// Nil: it said nothing, or too long ago to show.
    static func now(_ id: String) -> ComputerStats? {
        #if DEBUG
        if Debug.demo != nil { return demo(id) }
        #endif
        return book.last[id].flatMap { $0.at.timeIntervalSinceNow > -kept ? $0.stats : nil }
    }

    /// The last it said, however long ago, and when.
    static func last(_ id: String) -> (Date, ComputerStats)? {
        #if DEBUG
        if Debug.demo != nil { return demo(id).map { (.now, $0) } }
        #endif
        return book.last[id].map { ($0.at, $0.stats) }
    }

    /// Oldest first.
    static func history(_ id: String) -> [Point] {
        #if DEBUG
        if Debug.demo != nil { return demoHistory(id) }
        #endif
        return book.points[id] ?? []
    }

    static func heard(_ stats: ComputerStats, from id: String) {
        let now = Date.now
        book.last[id] = (now, stats)
        let memory = stats.memoryTotal.flatMap { total in total > 0 ? stats.memoryUsed.map { Double($0) / Double(total) } : nil }
        book.points[id] = (book.points[id] ?? []).filter { now.timeIntervalSince($0.at) < kept } + [Point(at: now, cpu: stats.cpu, memory: memory)]
    }

    static func forget(_ id: String) {
        book.last[id] = nil
        book.points[id] = nil
    }

    #if DEBUG
    private static func demo(_ id: String) -> ComputerStats? {
        guard let computer = Debug.demo?.first(where: { $0.id == id }), computer.online != false, !computer.needsTailscale else { return nil }
        let mac = computer.os == "macos", laptop = id == "MacBook Pro" || id == "ThinkPad X1"
        return ComputerStats(
            chip: mac ? "Apple M1 Max" : "Intel Core i7-12700K", cores: mac ? 10 : 12, system: mac ? "macOS 26.5" : computer.os == "linux" ? "Ubuntu 24.04" : "Windows 11",
            cpu: 0.23, memoryUsed: 38_900_000_000, memoryTotal: 68_719_476_736, diskFree: 318_000_000_000, diskTotal: 1_000_000_000_000,
            down: 1_454_000, up: 26_400, battery: laptop ? 0.86 : nil, plugged: true, uptime: 691_020)
    }

    private static func demoHistory(_ id: String) -> [Point] {
        guard demo(id) != nil else { return [] }
        let end = Date.now
        return (0..<30).map { i in
            let at = end.addingTimeInterval(Double(i - 29) * 5)
            let cpu: Double = i == 15 ? 0.7 : 0.23 + 0.12 * sin(Double(i))
            let memory: Double = 0.45 + Double(i / 6) * 0.03
            return Point(at: at, cpu: cpu, memory: memory)
        }
    }
    #endif
}
