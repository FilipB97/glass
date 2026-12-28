import SwiftUI
import VisionKit

/// A computer by its code, its link, or its name.
struct AddSheet: View {
    let home: HomeModel
    @State private var what = ""
    @State private var problem: String?
    @State private var opening = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        NavigationStack {
            Form {
                if DataScannerViewController.isSupported {
                    Section {
                        Scanner { found in
                            guard !opening else { return }
                            what = found
                            go()
                        }
                        .aspectRatio(1.35, contentMode: .fit)
                        .listRowInsets(EdgeInsets())
                        .accessibilityLabel("Scan a QR code")
                    } footer: {
                        Text("Choose Share in Glass on your computer, then scan the QR code.")
                    }
                }
                Section {
                    HStack(spacing: 8) {
                        TextField("Link, name or address", text: $what)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .submitLabel(.go).onSubmit(go)
                            .accessibilityLabel("Computer link, name or address")
                        PasteButton(payloadType: String.self) { s in
                            Task { @MainActor in
                                what = s.first ?? ""
                                go()
                            }
                        }
                        .labelStyle(.iconOnly).buttonBorderShape(.circle).controlSize(.extraLarge)
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                    }
                } footer: {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.bad)
                    } else {
                        Text("Use a Glass link, a name like mac-mini or an IP address.")
                    }
                }
                Button(opening ? "Opening…" : "Open", action: go)
                    .modifier(Main()).disabled(opening || what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Add a computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .presentationDetents(DataScannerViewController.isSupported || type.isAccessibilitySize ? [.large] : [.medium, .large])
    }

    private func go() {
        let asked = what.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, !opening else { return }
        opening = true
        problem = nil
        Task {
            defer { opening = false }
            do {
                let to = try await home.find(asked)
                dismiss()
                // One thing over the list at a time.
                try? await Task.sleep(for: .milliseconds(450))
                home.session = to
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Reader { Reader(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isGuidanceEnabled: true, isHighlightingEnabled: true)
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: DataScannerViewController, context: Context) { if !c.isScanning { try? c.startScanning() } }
    static func dismantleUIViewController(_ c: DataScannerViewController, coordinator: Reader) { c.stopScanning() }

    final class Reader: NSObject, DataScannerViewControllerDelegate {
        private let found: (String) -> Void
        private var last: String?
        init(_ found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in added {
                // The same code isn't tried over and over while it's in sight.
                guard let text = code.payloadStringValue, text != last else { continue }
                last = text
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                return found(text)
            }
        }
    }
}
