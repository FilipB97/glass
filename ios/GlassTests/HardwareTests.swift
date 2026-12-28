import Foundation
import Testing
@testable import Glass

@MainActor struct HardwareTests {
    private let report: Hardware = try! JSONDecoder().decode(Hardware.self, from: Data(#"""
        {"problems":[{"id":"slow-disk4","item":"disk4","bad":false,"text":"Stick runs at 480 Mbit/s, but can do 10 Gbit/s.","try":"Try another port."}],
         "sections":[
          {"id":"drives","title":"Drives","items":[{"id":"disk4","kind":"external","name":"Stick","detail":"1 GB free of 2 GB","speed":{"now":"480 Mbit/s","best":"10 Gbit/s"},"level":0.5}]},
          {"id":"usb","title":"USB","items":[{"id":"usb-1","kind":"hub","name":"Hub","items":[{"id":"usb-2","kind":"hub","name":"Second hub","items":[{"id":"usb-3","kind":"input","name":"Keyboard"}]},{"id":"usb-4","kind":"never heard of","name":"Lamp","later":true}]}]}]}
        """#.utf8))

    @Test func aReportAsAComputerSaysIt() {
        #expect(report.sections.map(\.title) == ["Drives", "USB"])
        #expect(report.item("disk4")?.speed == .init(now: "480 Mbit/s", best: "10 Gbit/s"))
        #expect(report.problems(of: "disk4").map(\.try) == ["Try another port."])
        #expect(report.problems(of: "usb-3").isEmpty)
    }

    @Test func eachThingUnderWhatItIsPluggedInto() {
        let rows = Hardware.rows(report.sections[1].items)
        #expect(rows.map(\.id) == ["usb-1", "usb-2", "usb-3", "usb-4"])
        #expect(rows.map(\.depth) == [0, 1, 2, 1])
        #expect(report.item("usb-3")?.name == "Keyboard")
        #expect(report.item("gone") == nil)
    }

    @Test func aKindFromANewerComputerHasAPictureToo() {
        #expect(!Hardware.symbol("never heard of").isEmpty)
    }

    @Test func onlyOwnersAreOfferedIt() throws {
        func owns(_ owner: Bool, _ feature: String) throws -> Bool {
            try JSONDecoder().decode(Abilities.self, from: Data(#"{"perms":{"owner":\#(owner)},"features":{\#(feature)}}"#.utf8)).owns("hardware")
        }
        #expect(try owns(true, #""hardware":true"#))
        #expect(try !owns(false, #""hardware":true"#))
        // A computer from before this.
        #expect(try !owns(true, ""))
    }
}
