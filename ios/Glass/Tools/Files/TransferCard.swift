import SwiftUI

/// Files on their way, in one line: over the picture, and at the bottom of the files.
struct TransferCard: View {
    let session: SessionModel
    @State private var listing = false

    var body: some View {
        let all = session.transfers
        if !all.isEmpty {
            HStack(spacing: 12) {
                Button { listing = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: Self.icon(all)).font(.title3).foregroundStyle(.accent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(Self.title(all)).font(.footnote.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Bar(fraction: Self.fraction(all))
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Shows each file")
                if all.count == 1 {
                    Button("Stop", systemImage: "xmark.circle.fill") { session.stop(file: all[0].number) }
                        .labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary).buttonStyle(.plain)
                        .frame(width: 44, height: 44).contentShape(.rect)
                        .padding(.trailing, -10)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, all.count == 1 ? 2 : 12)
            .frame(maxWidth: 360)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
            .sheet(isPresented: $listing) { TransferList(session: session) }
        }
    }

    static func title(_ all: [SessionModel.Transfer]) -> String {
        guard all.count > 1 else { return all.first.map { $0.paused ? "\($0.name) waits for the connection" : $0.name } ?? "" }
        return all.allSatisfy(\.up) ? "Sending \(all.count) files" : all.contains(where: \.up) ? "\(all.count) files on their way" : "Getting \(all.count) files"
    }

    static func icon(_ all: [SessionModel.Transfer]) -> String {
        all.allSatisfy(\.paused) ? "pause.circle" : all.allSatisfy(\.up) ? "arrow.up.circle" : all.contains(where: \.up) ? "arrow.up.arrow.down.circle" : "arrow.down.circle"
    }

    /// Nil: one of them doesn't say how big it is.
    static func fraction(_ all: [SessionModel.Transfer]) -> Double? {
        var (done, total) = (0.0, 0.0)
        for t in all {
            guard let size = t.total else { return nil }
            done += min(t.done, size)
            total += size
        }
        return total > 0 ? done / total : nil
    }
}

private struct Bar: View {
    let fraction: Double?
    var body: some View {
        if let fraction { ProgressView(value: fraction).tint(.accent) } else { ProgressView().progressViewStyle(.linear).tint(.accent) }
    }
}

/// Each of them, to stop.
private struct TransferList: View {
    let session: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(session.transfers) { t in
                HStack(spacing: 14) {
                    Image(systemName: TransferCard.icon([t])).font(.title3).foregroundStyle(.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                        if t.total != nil { Bar(fraction: TransferCard.fraction([t])) }
                        Text(details(t)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Button("Stop \(t.name)", systemImage: "xmark.circle.fill") { session.stop(file: t.number) }
                        .labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary).buttonStyle(.plain)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .overlay { if session.transfers.isEmpty { ContentUnavailableView("All Done", systemImage: "checkmark.circle") } }
            .navigationTitle("Transfers").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } }
                if session.transfers.count > 1 { ToolbarItem(placement: .topBarTrailing) { Button("Stop All", role: .destructive) { session.tools.files.stopAll() } } }
            }
        }
        .tint(.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }

    private func details(_ t: SessionModel.Transfer) -> String {
        if t.paused { return "Waits for the connection" }
        let done = Int64(t.done).formatted(.byteCount(style: .file))
        guard let total = t.total else { return done }
        return t.done == 0 ? "Waiting" : "\(done) of \(Int64(total).formatted(.byteCount(style: .file)))"
    }
}

/// What would be said over the picture, while the files cover it.
struct SheetNotices: View {
    let tool: FileTools
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let session = tool.session
        VStack(spacing: 8) {
            if !session.live {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting…").font(.footnote.weight(.medium))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color(uiColor: .secondarySystemBackground), in: .capsule)
            }
            if let toast = session.toast {
                HStack(spacing: 10) {
                    if let icon = toast.icon { Image(systemName: icon).foregroundStyle(.accent) }
                    Text(toast.text).font(.footnote.weight(.medium)).lineLimit(3)
                    if let file = toast.file { Button("Show") { tool.looking = file }.buttonStyle(.bordered).controlSize(.small) }
                    if let button = toast.button { Button(button.title) { session.press(button) }.buttonStyle(.bordered).controlSize(.small) }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
                .transition(.opacity)
            }
            TransferCard(session: session)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, session.live && session.toast == nil && session.transfers.isEmpty ? 0 : 8)
        .frame(maxWidth: .infinity)
        .animation(still ? nil : .smooth(duration: 0.25), value: session.toast)
    }
}
