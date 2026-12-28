import Foundation
import Testing
import UIKit
@testable import Glass

/// A look at a computer's screen, from a real host (`ios/e2e.sh` starts one).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GLASS_HOST"] != nil))
struct PeekTests {
    private var target: Target {
        let env = ProcessInfo.processInfo.environment
        return Target(name: "Test", dns: "http://\(env["GLASS_HOST"]!)", token: env["GLASS_TOKEN"])
    }

    @Test func itsScreenSmall() async throws {
        let look = try #require(try await Native.peek(target, have: ""))
        let jpeg = try #require(look.jpeg)
        let image = try #require(UIImage(data: jpeg))
        #expect(image.size.width <= 960 && image.size.width > 300)
        #expect(look.hash?.isEmpty == false)
    }

    @Test func howItsDoing() async throws {
        let look = try #require(try await Native.peek(target, have: nil))
        #expect(look.jpeg == nil)
        let stats = try #require(look.stats)
        #expect((0...1).contains(stats.cpu ?? -1))
        #expect(stats.memoryUsed ?? 0 > 0 && stats.memoryUsed! <= stats.memoryTotal ?? 0)
        #expect(stats.system?.isEmpty == false && stats.uptime ?? 0 > 0)
    }

    @Test func aPictureItHasIsNotSentAgain() async throws {
        // The test screen moves: only right after is it the same one.
        var again: Native.Look?
        for _ in 0..<3 {
            let first = try #require(try await Native.peek(target, have: ""))
            again = try await Native.peek(target, have: first.hash)
            if again?.hash == first.hash { break }
        }
        #expect(again != nil && again?.jpeg == nil)
    }

    @Test func noneWithoutAWayIn() async throws {
        var stranger = target
        stranger.dns = stranger.dns.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        stranger.token = nil
        #expect(try await Native.peek(stranger, have: "") == nil)
    }
}
