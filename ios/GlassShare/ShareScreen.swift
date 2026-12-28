import SwiftUI

struct ShareScreen: View {
    let share: Share

    var body: some View {
        NavigationStack {
            Group {
                switch share.state {
                case .left(let name):
                    ContentUnavailableView {
                        Label("Open Glass to send it", systemImage: "arrow.up.forward.app")
                    } description: {
                        Text("Not sent yet. Glass sends \(share.what) to \(name) the next time you open it.")
                    } actions: {
                        Button("Done") { share.close(true) }.buttonStyle(.borderedProminent).foregroundStyle(.accentInk)
                    }
                case .failed(let why):
                    ContentUnavailableView("Couldn’t share it", systemImage: "exclamationmark.triangle", description: Text(why))
                case _ where share.nothing:
                    ContentUnavailableView("Nothing to send", systemImage: "doc", description: Text("Glass sends photos, files, links and text."))
                case _ where share.cards.isEmpty:
                    ContentUnavailableView("No computers yet", systemImage: "desktopcomputer", description: Text("Open Glass and connect to a computer first."))
                default: list
                }
            }
            .navigationTitle("Glass")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !share.over {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { share.cancel() } }
                }
            }
        }
        .tint(.accent)
    }

    private var list: some View {
        List {
            Section {
                ForEach(share.cards) { card in
                    Button { share.send(to: card) } label: { Row(card: card, packing: share.state == .packing(card.id)) }
                        .disabled(share.state != .choosing)
                }
            } header: {
                Label("Send \(share.what) to", systemImage: share.symbol)
            } footer: {
                Text(share.symbol == "link" || share.symbol == "text.alignleft" ? "It goes on the computer’s clipboard." : "Files go to the computer’s Downloads folder.")
            }
        }
    }
}

private struct Row: View {
    let card: Card
    let packing: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: card.symbol).font(.title3).foregroundStyle(.accent).frame(width: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.name).foregroundStyle(Color.primary)
                Text(card.words(.now)).font(.footnote).foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 0)
            if packing { ProgressView() }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
