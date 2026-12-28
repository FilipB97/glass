import Charts
import SwiftUI

extension ComputerStats {
    var memoryFraction: Double? {
        guard let memoryUsed, let memoryTotal, memoryTotal > 0, memoryUsed >= 0 else { return nil }
        return Double(memoryUsed) / Double(memoryTotal)
    }

    var summary: String? {
        let values = [cpu.map { "CPU \(percent($0))" }, memoryFraction.map { "RAM \(percent($0))" }].compactMap { $0 }
        return values.isEmpty ? nil : values.joined(separator: "   ")
    }
}

private func percent(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0)))
}

struct ComputerDetails: View {
    let computer: Computer
    let connect: (Computer) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @State private var detent: PresentationDetent

    init(computer: Computer, connect: @escaping (Computer) -> Void) {
        self.computer = computer
        self.connect = connect
        let short = computer.online == false || Stats.now(computer.id) == nil
        _detent = State(initialValue: short ? .medium : .large)
    }

    var body: some View {
        let stats = computer.online == false ? nil : Stats.now(computer.id)
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        ComputerPicture(computer: computer)
                            .aspectRatio(1.6, contentMode: .fit)
                            .frame(maxWidth: 250)
                        if let description = hardware(stats) {
                            Text(description).font(.subheadline).foregroundStyle(.dim).multilineTextAlignment(.center)
                        }
                        if computer.asleep {
                            Button("Wake") { connect(computer) }.modifier(Main()).padding(.top, 4)
                        } else if computer.online != false {
                            Button(computer.needsTailscale ? "Open Tailscale" : "Connect") { connect(computer) }
                                .modifier(Main()).padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                if let stats { activity(stats) }
                Section {
                    LabeledContent("Connection", value: computer.state)
                    if let stats { system(stats) }
                }
            }
            .navigationTitle(computer.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } }
            }
        }
        .tint(.accent)
        .presentationDetents([.medium, .large], selection: $detent)
        .onAppear { if type.isAccessibilitySize { detent = .large } }
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .presentationDragIndicator(.visible)
    }

    private func hardware(_ stats: ComputerStats?) -> String? {
        var parts: [String] = []
        if let model = Store.models[computer.id], !model.isEmpty, model != computer.name { parts.append(model) }
        if let chip = stats?.chip, !chip.isEmpty { parts.append(chip) }
        if let cores = stats?.cores, cores > 0 { parts.append(cores == 1 ? "1 core" : "\(cores) cores") }
        if let total = stats?.memoryTotal, total > 0 { parts.append(total.formatted(.byteCount(style: .memory))) }
        if parts.isEmpty {
            switch computer.os {
            case "macos": parts.append("macOS")
            case "linux": parts.append("Linux")
            case "windows": parts.append("Windows")
            default: break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private func activity(_ stats: ComputerStats) -> some View {
        let history = Stats.history(computer.id)
        if stats.cpu != nil || stats.memoryUsed != nil {
            Section("Activity") {
                if let cpu = stats.cpu {
                    Reading(title: "CPU", value: percent(cpu), samples: history, metric: \.cpu)
                }
                if let used = stats.memoryUsed, used >= 0 {
                    let amount = used.formatted(.byteCount(style: .memory))
                    Reading(title: "Memory", value: stats.memoryFraction.map(percent) ?? amount,
                            detail: stats.memoryFraction == nil ? nil : "\(amount) used", samples: history, metric: \.memory)
                }
            }
        }
        if let free = stats.diskFree, free >= 0 {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Storage", value: "\(free.formatted(.byteCount(style: .file))) free")
                    if let total = stats.diskTotal, total > 0, free <= total {
                        ProgressView(value: Double(total - free), total: Double(total))
                            .accessibilityLabel("Storage used")
                        Text("\((total - free).formatted(.byteCount(style: .file))) of \(total.formatted(.byteCount(style: .file))) used")
                            .font(.footnote).foregroundStyle(.dim)
                    }
                }
                .padding(.vertical, 4)
            }
        } else if let total = stats.diskTotal, total > 0 {
            LabeledContent("Storage", value: total.formatted(.byteCount(style: .file)))
        }
    }

    @ViewBuilder private func system(_ stats: ComputerStats) -> some View {
        if let down = rate(stats.down) { LabeledContent("Download", value: down) }
        if let up = rate(stats.up) { LabeledContent("Upload", value: up) }
        if let battery = stats.battery { LabeledContent("Battery", value: percent(battery)) }
        if let plugged = stats.plugged { LabeledContent("Power", value: plugged ? "Plugged in" : "On battery") }
        if let seconds = stats.uptime, seconds > 0 {
            let duration = Duration.seconds(seconds)
            LabeledContent("Uptime", value: duration.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2, fractionalPart: .hide(rounded: .down))))
        }
        if let system = stats.system, !system.isEmpty { LabeledContent("System", value: system) }
    }

    private func rate(_ value: Double?) -> String? {
        guard let value, value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return "\(Int64(value.rounded()).formatted(.byteCount(style: .file, spellsOutZero: false)))/s"
    }
}

private struct Reading: View {
    let title: String
    let value: String
    var detail: String?
    let samples: [Stats.Point]
    let metric: KeyPath<Stats.Point, Double?>
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 16))
        let points = samples.filter { $0[keyPath: metric] != nil }
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).foregroundStyle(.dim)
                Text(value).font(.title2.weight(.semibold)).monospacedDigit()
                if let detail { Text(detail).font(.caption).foregroundStyle(.dim) }
            }
            .accessibilityElement(children: .combine)
            if points.count > 1 {
                if !type.isAccessibilitySize { Spacer(minLength: 0) }
                Chart(points) { point in
                    if let reading = point[keyPath: metric] {
                        LineMark(x: .value("Time", point.at), y: .value(title, reading))
                            .foregroundStyle(.accent)
                            .accessibilityValue(percent(reading))
                        if point.id == points.last?.id {
                            PointMark(x: .value("Time", point.at), y: .value(title, reading))
                                .foregroundStyle(.accent)
                                .symbolSize(28)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .chartYScale(domain: 0...1)
                .chartXAxis(.hidden).chartYAxis(.hidden)
                .frame(maxWidth: type.isAccessibilitySize ? .infinity : 160)
                .frame(height: 52)
                .accessibilityLabel("\(title) history")
            }
        }
        .padding(.vertical, 5)
    }
}
