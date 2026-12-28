import SwiftUI

/// Its displays as they look now, its windows, and how they're shown here.
struct DisplaysSheet: View {
    let tool: DisplayTools
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Displays(tool: tool, picked: { dismiss() })
                if tool.session.tools.welcome.has("windows") { Windows(tool: tool, picked: { dismiss() }) }
                ThisScreen(tool: tool)
                PictureQuality(tool: tool)
            }
            .navigationTitle("Displays")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
            .refreshable { tool.askForWindows() }
        }
        .tint(.accent)
        // Half of a tablet's sheet is little.
        .presentationDetents(UIDevice.current.userInterfaceIdiom == .pad ? [.large] : [.medium, .large])
        .onAppear { tool.askForWindows() }
    }
}

/// The displays, to pick from by what's on them.
private struct Displays: View {
    let tool: DisplayTools
    let picked: () -> Void
    @Environment(\.scenePhase) private var phase
    @ScaledMetric(relativeTo: .footnote) private var least: CGFloat = 136

    var body: some View {
        let session = tool.session
        let names = displayNames(session.displays)
        let shown = session.desk.ids
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: least, maximum: 260), spacing: 14, alignment: .top)], spacing: 14) {
                ForEach(ordered) { d in
                    let name = names[d.id] ?? "Display"
                    tile(name, d.main == true && session.displays.count > 1 ? "Main" : nil, on: shown == [d.id], shape: shape(d)) {
                        Preview(image: tool.previews[d.id])
                    } act: { tool.show(d.id) }
                }
                if session.displays.count > 1 {
                    tile("All Displays", nil, on: shown.count > 1, shape: ordered.first.map(shape) ?? 1.6) { together } act: { tool.showAll() }
                }
            }
            .padding(.vertical, 4)
        }
        // Only while they're looked at.
        .task(id: phase) {
            while phase == .active, !Task.isCancelled {
                tool.askForPreviews()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var ordered: [News.Display] { tool.session.displays.sorted { ($0.x ?? 0, $0.y ?? 0) < ($1.x ?? 0, $1.y ?? 0) } }
    private func shape(_ d: News.Display) -> CGFloat {
        guard let w = d.width, let h = d.height, w > 0, h > 0 else { return 1.6 }
        return CGFloat(w) / CGFloat(h)
    }

    /// All of them, side by side as small as they'll be.
    private var together: some View {
        HStack(spacing: 3) {
            ForEach(ordered.prefix(4)) { d in
                Preview(image: tool.previews[d.id]).aspectRatio(shape(d), contentMode: .fit).clipShape(.rect(cornerRadius: 3))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .tertiarySystemFill))
    }

    private func tile(_ name: String, _ note: String?, on: Bool, shape: CGFloat, @ViewBuilder picture: () -> some View, act: @escaping () -> Void) -> some View {
        let picture = picture()
        return Button {
            if !on { act() }
            picked()
        } label: {
            VStack(spacing: 7) {
                // The same height for each, whatever its shape: names line up.
                Color.clear.aspectRatio(1.6, contentMode: .fit).overlay {
                    picture
                        .aspectRatio(shape, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(on ? AnyShapeStyle(.accent) : AnyShapeStyle(.separator), lineWidth: on ? 3 : 1) }
                }
                HStack(spacing: 4) {
                    if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(.accent) }
                    Text(name).fontWeight(on ? .semibold : .regular)
                    if let note { Text(note).foregroundStyle(.secondary) }
                }
                .font(.footnote)
                .multilineTextAlignment(.center)
            }
            .contentShape(.rect)
        }
        .buttonStyle(Pressed())
        .accessibilityLabel([name, note].compactMap(\.self).joined(separator: ", "))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct Preview: View {
    let image: UIImage?

    var body: some View {
        if let image {
            Image(uiImage: image).resizable().interpolation(.high)
        } else {
            Rectangle().fill(Color(uiColor: .tertiarySystemFill))
                .overlay { Image(systemName: "display").font(.title2).foregroundStyle(.tertiary) }
        }
    }
}

/// One app's window, without the rest of the desktop.
private struct Windows: View {
    let tool: DisplayTools
    let picked: () -> Void

    var body: some View {
        Section("One Window") {
            if let apps = tool.apps {
                if apps.isEmpty { Text("No windows are open").foregroundStyle(.secondary) }
                ForEach(apps) { app in
                    if app.windows.count == 1, let w = app.windows.first {
                        row(w) { label(app.name, w.title == app.name ? "" : w.title, icon: app.id) }
                    } else {
                        DisclosureGroup {
                            ForEach(app.windows) { w in row(w) { Text(w.title.isEmpty ? app.name : w.title).lineLimit(2) } }
                        } label: { label(app.name, "\(app.windows.count) windows", icon: app.id) }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for windows…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ w: DisplayTools.Window, @ViewBuilder label: () -> some View) -> some View {
        let on = tool.session.desk.ids == [w.id]
        let label = label()
        return Button {
            if !on { tool.show(w) }
            picked()
        } label: {
            HStack {
                label
                Spacer(minLength: 8)
                if on { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.accent) }
            }
            .contentShape(.rect)
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func label(_ name: String, _ detail: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Group {
                if let image = tool.icons[icon] { Image(uiImage: image).resizable() } else { Image(systemName: "macwindow").font(.title3).foregroundStyle(.secondary) }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }
}

/// This device's screen as one of the computer's own.
private struct ThisScreen: View {
    let tool: DisplayTools

    var body: some View {
        let use = tool.screenUse
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        if tool.canExtend || tool.canFit {
            Section {
                if tool.canExtend {
                    Toggle("Use as second display", systemImage: "rectangle.on.rectangle", isOn: Binding { use.kind == .second } set: { tool.use($0 ? .second : .none) })
                }
                if tool.canFit {
                    Toggle("Fit desktop to this \(device)", systemImage: "arrow.up.left.and.arrow.down.right.rectangle", isOn: Binding { use.fits } set: { tool.use($0 ? .fit(tool.shares.first ?? 1) : .none) })
                    if case .fit(let share) = use.kind, tool.shares.count > 1 {
                        Picker("Size", systemImage: "textformat.size", selection: Binding { share } set: { tool.use(.fit($0)) }) {
                            ForEach(tool.shares, id: \.self) { s in Text(s == 1 ? "More space" : s == 0.75 ? "Medium" : "Larger text").tag(s) }
                        }
                    }
                }
            } header: {
                Text("This \(device)")
            } footer: {
                Text("\(tool.session.name)’s displays go back to how they were when you disconnect.")
            }
        }
    }
}

private struct PictureQuality: View {
    @Bindable var tool: DisplayTools

    var body: some View {
        @Bindable var session = tool.session
        Section {
            if session.canInput { Toggle("Sharp text", systemImage: "textformat", isOn: $session.sharp) }
            Picker("Low data", systemImage: "antenna.radiowaves.left.and.right.slash", selection: $tool.lowData) {
                Text("Off").tag(LowData.off)
                Text("In Low Data Mode").tag(LowData.auto)
                Text("On").tag(LowData.on)
            }
            Toggle("Connection details", systemImage: "gauge.with.dots.needle.33percent", isOn: $tool.showsNumbers)
        } header: {
            Text("Picture")
        } footer: {
            Text(session.canInput ? "Low data sends a smaller picture. Sharp text sends more, so only one is on at a time." : "Low data sends a smaller picture, for slow networks.")
        }
    }
}
