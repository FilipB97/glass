import SwiftUI

/// What kind of computer it is, to draw it as itself.
nonisolated enum DeviceKind: Sendable, CaseIterable {
    case macbook, laptop, imac, mini, studio, macPro, tower, server, display

    /// By what it says it is, or else by what it's called.
    static func of(model: String?, name: String, os: String) -> DeviceKind {
        // (Glass says `macos`, Tailscale `macOS`.)
        let os = os.lowercased()
        let named = [model ?? "", name].lazy.compactMap { guess($0.lowercased(), os) }.first
        return named ?? (os == "macos" ? .display : os == "windows" || os == "linux" ? .tower : .display)
    }

    private static func guess(_ s: String, _ os: String) -> DeviceKind? {
        func has(_ words: String...) -> Bool { words.contains { s.contains($0) } }
        if os == "macos" || os.isEmpty {
            if has("macbook", "mbp", "mba") { return .macbook }
            if has("imac") { return .imac }
            if has("mini") { return .mini }
            if has("studio") { return .studio }
            if has("mac pro", "mac-pro", "macpro") { return .macPro }
            if os == "macos" { return nil }
        }
        if has("laptop", "notebook", "thinkpad", "ideapad", "yoga", "xps 13", "xps 14", "xps 15", "xps 16", "zenbook", "vivobook", "elitebook", "probook", "chromebook", "matebook", "surface", "latitude", "zephyrus", "framework", "blade") { return .laptop }
        if has("server", "nas", "proxmox", "poweredge", "proliant", "rack", "homelab") { return .server }
        if has("nuc", "raspberry", "mini", "beelink", "minisforum") { return .mini }
        if has("tower", "desktop", "gaming", "workstation", "optiplex", "precision") { return .tower }
        return nil
    }

    var name: String {
        switch self {
        case .macbook: "MacBook"
        case .laptop: "Laptop"
        case .imac: "iMac"
        case .mini: "Small desktop"
        case .studio: "Mac Studio"
        case .macPro: "Mac Pro"
        case .tower: "Desktop"
        case .server: "Server"
        case .display: "Computer"
        }
    }
}

/// A computer, drawn, with something on its screen.
struct DeviceArt<Screen: View>: View {
    let kind: DeviceKind
    /// The real one, if it has sent it.
    var portrait: Portrait?
    @ViewBuilder let screen: Screen
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { room in
            let u = room.size.width / 100
            ZStack {
                if let portrait, let display = portrait.display {
                    real(portrait, display, u)
                } else { switch kind {
                case .macbook: laptop(u * 1.12, dark: false)
                case .laptop: laptop(u * 1.12, dark: true)
                case .imac: imac(u * 1.07)
                case .display: monitor(u * 1.23)
                default:
                    HStack(alignment: .bottom, spacing: 3 * u) {
                        monitor(u * 1.19)
                        if let portrait { beside(portrait, u) } else { box(u) }
                    }
                } }
            }
            .frame(width: room.size.width, height: room.size.height * 0.90, alignment: .bottom)
        }
        .accessibilityHidden(true)
    }

    // MARK: Metal, as light falls on it

    private var silver: LinearGradient {
        LinearGradient(colors: scheme == .dark ? [Color(white: 0.72), Color(white: 0.52)] : [Color(white: 0.90), Color(white: 0.72)], startPoint: .top, endPoint: .bottom)
    }
    private var graphite: LinearGradient {
        LinearGradient(colors: scheme == .dark ? [Color(white: 0.34), Color(white: 0.22)] : [Color(white: 0.30), Color(white: 0.17)], startPoint: .top, endPoint: .bottom)
    }

    private func glass(_ w: CGFloat, _ h: CGFloat, corner: CGFloat, edge: CGFloat) -> some View {
        screen
            .frame(width: w - edge * 2, height: h - edge * 2)
            .clipShape(.rect(cornerRadius: max(0.5, corner - edge)))
            .frame(width: w, height: h)
            .background(.black, in: .rect(cornerRadius: corner))
    }

    private func shadow(_ w: CGFloat, _ u: CGFloat) -> some View {
        Ellipse().fill(.black.opacity(scheme == .dark ? 0.65 : 0.24)).frame(width: w, height: 1.8 * u).blur(radius: 0.95 * u)
    }

    // MARK: The real ones

    /// With a display of its own: what it showed last is behind the hole where that was.
    private func real(_ p: Portrait, _ display: CGRect, _ u: CGFloat) -> some View {
        let fit = min(90 * u / p.image.size.width, 51 * u / p.image.size.height)
        let (w, h) = (p.image.size.width * fit, p.image.size.height * fit)
        return ZStack(alignment: .topLeading) {
            screen
                .frame(width: display.width * w, height: display.height * h)
                .background(.black)
                .offset(x: display.minX * w, y: display.minY * h)
            Image(uiImage: p.image).resizable().interpolation(.high)
        }
        .frame(width: w, height: h)
        .background(alignment: .bottom) { shadow(w * 0.96, u).offset(y: 1.2 * u) }
    }

    private func beside(_ p: Portrait, _ u: CGFloat) -> some View {
        let ratio = p.image.size.width / max(1, p.image.size.height)
        let w = min((kind == .studio ? 21 : 18) * u, 33 * u * ratio)
        return Image(uiImage: p.image).resizable().interpolation(.high).frame(width: w, height: w / ratio)
            .background(alignment: .bottom) { shadow(w, u).offset(y: 1.2 * u) }
    }

    // MARK: Each of them

    private func laptop(_ u: CGFloat, dark: Bool) -> some View {
        VStack(spacing: 0) {
            glass(64 * u, 41.5 * u, corner: 2.2 * u, edge: 1.2 * u)
                .overlay(alignment: .top) {
                    if !dark { UnevenRoundedRectangle(bottomLeadingRadius: 0.8 * u, bottomTrailingRadius: 0.8 * u).fill(.black).frame(width: 8 * u, height: 2.6 * u) }
                }
                .padding(0.35 * u)
                .background(dark ? graphite : silver, in: .rect(topLeadingRadius: 2.6 * u, topTrailingRadius: 2.6 * u))
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(topLeadingRadius: 0.4 * u, bottomLeadingRadius: 2 * u, bottomTrailingRadius: 2 * u, topTrailingRadius: 0.4 * u)
                    .fill(dark ? graphite : silver)
                UnevenRoundedRectangle(bottomLeadingRadius: 0.9 * u, bottomTrailingRadius: 0.9 * u).fill(.black.opacity(0.22)).frame(width: 11 * u, height: 1 * u)
            }
            .frame(width: 80 * u, height: 2.7 * u)
            .background(alignment: .bottom) { shadow(78 * u, u).offset(y: 1.4 * u) }
        }
    }

    private func monitor(_ u: CGFloat) -> some View {
        VStack(spacing: 0) {
            glass(56 * u, 33 * u, corner: 1.1 * u, edge: 0.9 * u)
                .padding(0.3 * u)
                .background(silver, in: .rect(cornerRadius: 1.4 * u))
            Rectangle().fill(silver).brightness(-0.08).frame(width: 9 * u, height: 6 * u)
            RoundedRectangle(cornerRadius: 0.5 * u).fill(silver).frame(width: 18 * u, height: 1.1 * u)
                .background(alignment: .bottom) { shadow(22 * u, u).offset(y: 1 * u) }
        }
    }

    private func imac(_ u: CGFloat) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                glass(62 * u, 36 * u, corner: 1.4 * u, edge: 1.4 * u)
                silver.frame(width: 62 * u, height: 5 * u)
            }
            .clipShape(.rect(cornerRadius: 1.8 * u))
            Rectangle().fill(silver).brightness(-0.08).frame(width: 12 * u, height: 5 * u)
            RoundedRectangle(cornerRadius: 0.4 * u).fill(silver).frame(width: 19 * u, height: 1 * u)
                .background(alignment: .bottom) { shadow(24 * u, u).offset(y: 1 * u) }
        }
    }

    @ViewBuilder private func box(_ u: CGFloat) -> some View {
        switch kind {
        case .mini: aluminium(18 * u, 6.2 * u, u, slot: false)
        case .studio: aluminium(21 * u, 9.4 * u, u, slot: true)
        case .macPro:
            RoundedRectangle(cornerRadius: 1.4 * u).fill(silver)
                .overlay {
                    Grid(horizontalSpacing: 0.9 * u, verticalSpacing: 0.9 * u) {
                        ForEach(0..<12, id: \.self) { _ in GridRow { ForEach(0..<6, id: \.self) { _ in Circle().fill(.black.opacity(0.55)).frame(width: 1.4 * u, height: 1.4 * u) } } }
                    }
                }
                .overlay(alignment: .top) { Capsule().stroke(silver, lineWidth: 0.9 * u).frame(width: 12 * u, height: 4 * u).offset(y: -2.2 * u) }
                .frame(width: 18 * u, height: 31 * u)
                .background(alignment: .bottom) { shadow(20 * u, u).offset(y: 1.2 * u) }
        case .server:
            VStack(spacing: 0.8 * u) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 0.7 * u).fill(graphite).frame(width: 20 * u, height: 5.4 * u)
                        .overlay(alignment: .leading) { HStack(spacing: 0.9 * u) { dot(.good, 0.9 * u); dot(i == 1 ? .warn : .good, 0.9 * u) }.padding(.leading, 1.8 * u) }
                        .overlay(alignment: .trailing) { HStack(spacing: 0.7 * u) { ForEach(0..<5, id: \.self) { _ in Capsule().fill(.white.opacity(0.22)).frame(width: 0.6 * u, height: 2.8 * u) } }.padding(.trailing, 1.8 * u) }
                }
            }
            .background(alignment: .bottom) { shadow(24 * u, u).offset(y: 1.2 * u) }
        default:
            RoundedRectangle(cornerRadius: 1.4 * u).fill(graphite)
                .overlay(alignment: .top) {
                    VStack(spacing: 1.4 * u) {
                        dot(.white.opacity(0.9), 1 * u)
                        Capsule().fill(.white.opacity(0.16)).frame(width: 9 * u, height: 0.6 * u)
                    }
                    .padding(.top, 2.6 * u)
                }
                .frame(width: 16 * u, height: 32 * u)
                .background(alignment: .bottom) { shadow(18 * u, u).offset(y: 1.2 * u) }
        }
    }

    /// A small desktop Mac from the front: two ports, a light, and air let in under it.
    private func aluminium(_ w: CGFloat, _ h: CGFloat, _ u: CGFloat, slot: Bool) -> some View {
        VStack(spacing: 0) {
            UnevenRoundedRectangle(topLeadingRadius: 0.7 * u, bottomLeadingRadius: 0.2 * u, bottomTrailingRadius: 0.2 * u, topTrailingRadius: 0.7 * u)
                .fill(silver)
                // Round at its corners: darker where it turns away.
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .white.opacity(0.35), location: 0), .init(color: .black.opacity(0.24), location: 0.035), .init(color: .clear, location: 0.13),
                        .init(color: .clear, location: 0.87), .init(color: .black.opacity(0.24), location: 0.965), .init(color: .white.opacity(0.35), location: 1),
                    ], startPoint: .leading, endPoint: .trailing)
                }
                .overlay(alignment: .topLeading) {
                    let y = h * (slot ? 0.76 : 0.63)
                    ZStack {
                        ForEach(slot ? [0.16, 0.235] : [0.21, 0.325], id: \.self) { x in Capsule().fill(.black.opacity(0.85)).frame(width: 0.5 * u, height: 1.4 * u).position(x: x * w, y: y) }
                        if slot { Capsule().fill(.black.opacity(0.85)).frame(width: 3.4 * u, height: 0.4 * u).position(x: 0.38 * w, y: y) }
                        dot(.white, 0.45 * u).position(x: (slot ? 0.84 : 0.69) * w, y: y)
                        if !slot { dot(.black.opacity(0.85), 0.7 * u).position(x: 0.785 * w, y: y) }
                    }
                }
                .frame(width: w, height: h)
            Foot().fill(Color(white: slot ? 0.35 : 0.09))
                .overlay { HStack(spacing: 0.34 * u) { ForEach(0..<Int(w / max(0.01, u) * 1.08), id: \.self) { _ in Rectangle().fill(.white.opacity(0.13)).frame(width: 0.2 * u) } }.padding(.vertical, 0.15 * u) }
                .frame(width: w * 0.85, height: 1.1 * u)
        }
        .background(alignment: .bottom) { shadow(w * 0.82, u).offset(y: 1.1 * u) }
    }

    private func dot(_ color: Color, _ size: CGFloat) -> some View { Circle().fill(color).frame(width: size, height: size) }
}

/// Narrower at the bottom.
nonisolated private struct Foot: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.addLines([CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX - r.height, y: r.maxY), CGPoint(x: r.minX + r.height, y: r.maxY)])
        p.closeSubpath()
        return p
    }
}
