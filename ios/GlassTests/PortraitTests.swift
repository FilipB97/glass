import Testing
import UIKit
@testable import Glass

@MainActor
struct PortraitTests {
    /// A grey computer with a blue display, and an empty margin around it.
    private var png: Data {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 200, height: 160), format: f).pngData { c in
            UIColor.darkGray.setFill(); c.fill(CGRect(x: 20, y: 20, width: 160, height: 120))
            UIColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1).setFill(); c.fill(CGRect(x: 30, y: 30, width: 140, height: 80))
        }
    }

    private func soon(_ yes: () -> Bool) async -> Bool {
        for _ in 0..<200 { if yes() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return yes()
    }

    @Test func itsDisplayIsCutOut() throws {
        let p = try #require(Portraits.read(png))
        #expect(p.image.size == CGSize(width: 160, height: 120))
        let d = try #require(p.display)
        #expect(abs(d.minX - 10.0 / 160) < 0.02 && abs(d.width - 140.0 / 160) < 0.02 && abs(d.height - 80.0 / 120) < 0.02)
    }

    @Test func nobodyWaitsForItAndRemovedIsRemoved() async {
        let id = "portrait-test-\(UUID())"
        Portraits.keep(png, for: id)
        #expect(Portraits.portrait(id) == nil, "read elsewhere, not while the screen is drawn")
        #expect(await soon { Portraits.portrait(id) != nil })
        // Removed while another is being read: that one doesn't come back.
        Portraits.keep(png, for: id)
        Portraits.remove(id)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(Portraits.portrait(id) == nil)
    }
}
