import QuickLook
import SwiftUI

/// Shows a file that came, with a way to share or save it.
struct Quick: UIViewControllerRepresentable {
    let file: URL

    func makeCoordinator() -> Source { Source(file) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return UINavigationController(rootViewController: c)
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        private let file: URL
        init(_ file: URL) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { file as NSURL }
    }
}
