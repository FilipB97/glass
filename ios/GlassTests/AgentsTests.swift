import CoreGraphics
import Foundation
import Testing
@testable import Glass

struct AgentsTests {
    private func events(_ json: String) throws -> [ChatEvent] { try JSONDecoder().decode([ChatEvent].self, from: Data(json.utf8)) }
    private func log(_ json: String) throws -> ChatLog {
        var l = ChatLog()
        for e in try events(json) { l.add(e, .claude) }
        return l
    }

    @Test func aTurnReadsAsMessagesStepsAndAnAnswer() throws {
        let l = try log(#"""
        [{"kind":"user","text":"Hi","n":1},{"kind":"init","glass":"on","n":2},{"kind":"delta","text":"Loo"},{"kind":"text","text":"Looking.","n":3},
         {"kind":"tool","tool":"a","name":"Bash","summary":"ls","input":{"command":"ls\n-la"},"n":4},
         {"kind":"tool","tool":"b","name":"Read","summary":"~/x","input":{"file_path":"/x"},"n":5},
         {"kind":"toolResult","tool":"b","error":true,"text":"gone","n":6},{"kind":"toolResult","tool":"a","error":false,"text":"ok","n":7},
         {"kind":"text","text":"Done.","n":8},{"kind":"result","ok":true,"error":null,"ms":42000,"n":9}]
        """#)
        try #require(l.rows.count == 5)
        #expect(l.rows[0].kind == .you("Hi"))
        guard case .steps(let steps) = l.rows[2].kind else { Issue.record("no steps"); return }
        #expect(steps.map(\.state) == [.done, .failed])
        #expect(steps[0].parts == [ChatPart(title: "Command", text: "ls\n-la")])
        guard case .note(let said) = l.rows[4].kind else { Issue.record("no note"); return }
        #expect(said.contains("42"))
        #expect(l.live.isEmpty)
    }

    @Test func anEventThatCameTwiceShowsOnce() throws {
        let l = try log(#"[{"kind":"user","text":"Hi","n":1},{"kind":"user","text":"Hi","n":1}]"#)
        #expect(l.rows.count == 1)
    }

    @Test func questionsAreAnsweredOrWithdrawn() throws {
        var l = try log(#"""
        [{"kind":"ask","request":"r1","name":"Edit","summary":"~/a","input":{"file_path":"/a","old_string":"x","new_string":"y"},"n":1},
         {"kind":"ask","request":"r2","name":"AskUserQuestion","input":{"questions":[{"question":"Which?","multiSelect":true,"options":[{"label":"A","description":"first"},{"label":"B"}]}]},"n":2}]
        """#)
        guard case .ask(let edit) = l.rows[0].kind, case .ask(let which) = l.rows[1].kind else { Issue.record("no asks"); return }
        #expect(edit.parts.map(\.added) == [nil, false, true])
        #expect(which.questions.first?.several == true && which.questions.first?.options.map(\.label) == ["A", "B"])
        for e in try events(#"[{"kind":"answered","request":"r1","allow":true,"n":3},{"kind":"result","ok":false,"error":"Interrupted","n":4}]"#) { l.add(e, .claude) }
        guard case .ask(let a) = l.rows[0].kind, case .ask(let b) = l.rows[1].kind else { return }
        #expect(a.verdict == "Allowed" && b.verdict == "Withdrawn")
        #expect(l.rows.last?.kind == .note("Stopped"))
    }

    @Test func markdownInParts() {
        var r = MarkdownReader()
        let b = r.blocks("# Top\nSome `code` and\nmore\n\n- one\n  - two\n1. first\n- [x] did\n> said\n\n| a | b |\n|---|:-:|\n| 1 |\n\n```swift\nlet a = 1\n\n# no\n```\nend [f](a.swift) [w](https://a.b)\n---")
        let kinds = b.map { k -> String in
            switch k.kind {
            case .text: "text"
            case .heading(let n, _): "h\(n)"
            case .item(let d, let m, _): "\(d)\(m)"
            case .quote: "quote"
            case .code(let l, let c): "\(l):\(c)"
            case .table(let rows): "table \(rows.map(\.count))"
            case .rule: "rule"
            }
        }
        #expect(kinds == ["h1", "text", "0•", "1•", "01.", "0☑", "quote", "table [2, 2]", "swift:let a = 1\n\n# no", "text", "rule"])
        guard case .text(let end) = b[9].kind else { return }
        #expect(end.runs.compactMap(\.link).map(\.absoluteString) == ["https://a.b"])
    }

    @Test func whatsWrittenStaysWhileMoreComes() {
        var r = MarkdownReader()
        let whole = "First.\n\n```js\nlet a\n```\n\nLast **words**."
        let all = r.blocks(whole)
        // A block that isn't closed yet is code already.
        #expect(r.blocks("First.\n\n```js\nlet").last?.kind == .code(language: "js", "let"))
        #expect(Array(r.blocks(whole + "\n\nMore").prefix(3)) == all)
    }

    @Test func aLongReplyIsReadQuickly() {
        var r = MarkdownReader()
        let part = "## Title\n\nSome **bold** words with `code` in them.\n\n- one\n- two\n\n```js\nlet a = 1\n```\n\n"
        let long = String(repeating: part, count: 200)
        _ = r.blocks(long)
        let took = ContinuousClock().measure { for _ in 0..<5 { _ = r.blocks(long) } }
        #expect(took < .seconds(1), "\(took)")
    }

    @Test func questionsKeepOffWhatTheyreAbout() {
        let phone = CGRect(x: 0, y: 0, width: 402, height: 874)
        let under = AgentOverlay.place(in: phone, picture: CGRect(x: 0, y: 114, width: 402, height: 226), about: CGPoint(x: 200, y: 200))
        #expect(under.top && under.rect.minY > 340)
        let side = CGRect(x: 0, y: 0, width: 874, height: 402)
        #expect(AgentOverlay.place(in: side, picture: side, about: CGPoint(x: 400, y: 380)).top)
        #expect(!AgentOverlay.place(in: side, picture: side, about: CGPoint(x: 400, y: 40)).top)
    }

    @Test func whatAnAgentSays() throws {
        let ask = try JSONDecoder().decode(AgentAsk.self, from: Data(#"{"t":"agentAsk","id":7,"kind":"consent","text":"Bot wants to see. Tap the number. [abc_-1]","choices":["12","34"]}"#.utf8))
        #expect(ask.words == "Bot wants to see. Tap the number.")
        #expect(AgentStep.words("open", "Safari").0 == "Opening Safari")
        #expect(ChatStep.title("mcp__glass__type_text") == "glass: type text")
        // From a computer newer than this app.
        guard case .other = try JSONDecoder().decode(ChatNews.self, from: Data(#"{"t":"chats","op":"sing"}"#.utf8)) else { Issue.record("understood?"); return }
    }
}
