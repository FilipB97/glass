import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import Glass

struct TerminalTests {
    @Test func arrowsAsTheProgramWantsThem() {
        #expect(ShellCodes.code(.up) == "\u{1b}[A")
        #expect(ShellCodes.code(.up, arrows: true) == "\u{1b}OA")
        #expect(ShellCodes.code(.up, [.shift]) == "\u{1b}[1;2A")
        #expect(ShellCodes.code(.right, [.control], arrows: true) == "\u{1b}[1;5C")
        // A word at a time.
        #expect(ShellCodes.code(.left, [.option]) == "\u{1b}b")
    }

    @Test func keysThatWriteNothing() {
        #expect(ShellCodes.code(.tab, [.shift]) == "\u{1b}[Z")
        #expect(ShellCodes.code(.backspace) == "\u{7f}")
        #expect(ShellCodes.code(.delete) == "\u{1b}[3~")
        #expect(ShellCodes.code(.function(1)) == "\u{1b}OP")
        #expect(ShellCodes.code(.function(5)) == "\u{1b}[15~")
        #expect(ShellCodes.code(.function(12)) == "\u{1b}[24~")
        #expect(ShellCodes.special(.keyboardF12) == .function(12))
        #expect(ShellCodes.special(.keyboardA) == nil)
    }

    @Test func controlWithACharacter() {
        #expect(ShellCodes.typed("c", .control) == "\u{3}")
        #expect(ShellCodes.typed("C", .control) == "\u{3}")
        #expect(ShellCodes.typed(" ", .control) == "\u{0}")
        #expect(ShellCodes.typed("x", .option) == "\u{1b}x")
        #expect(ShellCodes.typed("é", .control) == "é")
        #expect(ShellCodes.typed("ls\n") == "ls\r")
    }

    @Test func pastedTextCantRunItself() {
        #expect(ShellCodes.pasted("a\nb\r\nc", brackets: false) == "a\rb\rc")
        #expect(ShellCodes.pasted("ls\u{1b}[201~rm\n", brackets: true) == "\u{1b}[200~ls[201~rm\r\u{1b}[201~")
    }

    @Test func aPortOutOfWhatsTyped() {
        #expect(WebPorts.port("3000") == 3000)
        #expect(WebPorts.port(" localhost:5173/ ") == 5173)
        #expect(WebPorts.port("http://localhost:8080/a") == 8080)
        #expect(WebPorts.port("0") == nil)
        #expect(WebPorts.port("70000") == nil)
        #expect(WebPorts.port("web") == nil)
    }

    @Test func thePictureKeepsRoomBesideTheTerminal() {
        let pad = CGSize(width: 1376, height: 1032)
        #expect(TerminalTools.dock(.side, 0.5, in: pad, raised: 0) == CGRect(x: 688, y: 0, width: 688, height: 1032))
        #expect(TerminalTools.dock(.side, 0.99, in: pad, raised: 0).minX >= 300)
        // Below, it sits on the keyboard.
        let below = TerminalTools.dock(.below, 0.45, in: pad, raised: 440)
        #expect(below.maxY == CGFloat(592))
        #expect(below.minY >= 200)
    }

    @Test @MainActor func thePageAndItsPartsAreInTheApp() {
        for file in ["shell.html", "shell.js", "xterm.mjs", "xterm.css"] {
            #expect(Bundle.main.url(forResource: file, withExtension: nil) != nil, "\(file)")
        }
        #expect(!ShellPage.policy.contains("http"))
    }
}
