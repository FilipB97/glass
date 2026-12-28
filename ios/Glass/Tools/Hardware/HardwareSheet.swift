import SwiftUI

/// What's wrong first, then everything there is; a page for each. Side by side where there's
/// room.
struct HardwareSheet: View {
    let tool: HardwareTools
    @State private var picked: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        NavigationSplitView {
            Group {
                if let report = tool.report {
                    HardwareList(report: report, picked: $picked)
                } else {
                    ProgressView("Reading the hardware…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Hardware")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
            .refreshable { tool.again() }
            .navigationSplitViewColumnWidth(min: 320, ideal: 380)
        } detail: {
            if let report = tool.report, let id = picked, let item = report.item(id) {
                NavigationStack { HardwarePage(tool: tool, id: item.id) }.id(id)
            } else {
                ContentUnavailableView("Nothing chosen", systemImage: "cpu", description: Text("Choose something to see more about it."))
            }
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .bottom) { Plugged(text: tool.news) }
        .sensoryFeedback(.impact, trigger: tool.news) { $1 != nil }
        .tint(.accent)
        .presentationDetents(UIDevice.current.userInterfaceIdiom == .pad ? [.large] : [.medium, .large])
        .presentationSizing(.page)
        // Pulled out while its page was open: back to the list.
        .onChange(of: tool.report) { before, now in
            if let id = picked, let now, now.item(id) == nil { picked = nil }
            // Beside the list there's room for one from the start: what's wrong, or the computer.
            if before == nil, picked == nil, width == .regular { picked = now?.problems.first?.item ?? now?.sections.first?.items.first?.id }
        }
        .onChange(of: phase, initial: true) { tool.watch(phase != .background) }
        .onDisappear { tool.closed() }
    }
}

/// What was just plugged in or pulled out.
private struct Plugged: View {
    let text: String?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack {
            if let text {
                Text(text)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.regularMaterial, in: .capsule)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                    .padding()
                    .transition(still ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    // Already said.
                    .accessibilityHidden(true)
            }
        }
        .animation(.snappy, value: text)
        .allowsHitTesting(false)
    }
}

private struct HardwareList: View {
    let report: Hardware
    @Binding var picked: String?

    var body: some View {
        let slow = Set(report.problems.compactMap(\.item))
        List(selection: $picked) {
            Section {
                if report.problems.isEmpty {
                    Label { Text("No problems found") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        .selectionDisabled()
                }
                ForEach(report.problems) { p in
                    // Two problems can be about one thing: only the things are for picking.
                    Button { picked = p.item } label: { ProblemText(problem: p) }
                        .buttonStyle(.plain)
                        .disabled(p.item == nil)
                        .selectionDisabled()
                }
            }
            ForEach(report.sections) { s in
                Section(s.title) {
                    ForEach(Hardware.rows(s.items)) { row in
                        NavigationLink(value: row.id) { ItemRow(item: row.item, slow: slow.contains(row.id)) }
                            .padding(.leading, CGFloat(min(row.depth, 4)) * 18)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 12, for: .scrollContent)
    }
}

private struct ProblemText: View {
    let problem: Hardware.Problem

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(problem.text)
                Text(problem.try).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        } icon: {
            Image(systemName: problem.bad ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(problem.bad ? .red : .orange)
                .accessibilityLabel(problem.bad ? "Serious problem" : "Problem")
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ItemRow: View {
    let item: Hardware.Item
    let slow: Bool
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        // Beside its name, or under it when the text is big.
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))
        Label {
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                    if let detail = item.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    if let level = item.level { ProgressView(value: min(max(level, 0), 1)).accessibilityHidden(true).padding(.top, 2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let speed = item.speed {
                    HStack(spacing: 4) {
                        if slow { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Slower than it could be") }
                        Text(speed.now).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.subheadline)
                }
            }
        } icon: { Image(systemName: Hardware.symbol(item.kind)) }
            .accessibilityElement(children: .combine)
    }
}

private struct HardwarePage: View {
    let tool: HardwareTools
    let id: String

    var body: some View {
        if let report = tool.report, let item = report.item(id) {
            let problems = report.problems(of: id)
            let inside = item.items ?? []
            List {
                if !problems.isEmpty { Section { ForEach(problems) { ProblemText(problem: $0) } } }
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: Hardware.symbol(item.kind)).font(.largeTitle).foregroundStyle(.tint).frame(minWidth: 44).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.headline)
                            if let detail = item.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                            if let level = item.level { ProgressView(value: min(max(level, 0), 1)).accessibilityHidden(true).padding(.top, 6) }
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
                if let speed = item.speed {
                    Section {
                        LabeledContent("Speed now", value: speed.now)
                        if let best = speed.best { LabeledContent("Could be", value: best) }
                    }
                }
                if let facts = item.facts, !facts.isEmpty {
                    Section { ForEach(facts, id: \.name) { LabeledContent($0.name, value: $0.value).textSelection(.enabled) } }
                }
                if !inside.isEmpty {
                    Section(["hub", "thunderbolt", "port"].contains(item.kind) ? "Plugged into it" : "Part of it") {
                        ForEach(inside) { i in
                            NavigationLink { HardwarePage(tool: tool, id: i.id) } label: { ItemRow(item: i, slow: !report.problems(of: i.id).isEmpty) }
                        }
                    }
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Disconnected", systemImage: "cable.connector.slash", description: Text("It’s no longer plugged in."))
        }
    }
}
