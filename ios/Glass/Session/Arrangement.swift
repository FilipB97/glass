import CoreGraphics

/// Where everything in a session goes, for any size a device has or folds into.
nonisolated struct Arrangement: Equatable, Sendable {
    /// The computer's screen.
    var picture: CGRect
    /// The name and the menu, over the picture. Nil: the controls lie on the picture instead.
    var header: CGRect?
    /// The trackpad, and the buttons under it.
    var deck: CGRect?
    /// The deck has its row of buttons: not while the keyboard is up.
    var buttons = true
    /// How much of the picture's foot the keyboard hides.
    var covered: CGFloat = 0
    /// Where messages go: not across a fold.
    var centre: CGRect

    struct Edges: Equatable, Sendable {
        var top: CGFloat = 0, leading: CGFloat = 0, bottom: CGFloat = 0, trailing: CGFloat = 0

        enum Side: Sendable { case leading, trailing }
        /// The side where the system keeps the camera, the time and apps' buttons (iPhone Duo).
        /// Other iPhones on their side keep both sides equally clear.
        var strip: Side? {
            guard max(leading, trailing) >= 44, abs(leading - trailing) >= 30 else { return nil }
            return leading > trailing ? .leading : .trailing
        }
        var stripWidth: CGFloat { strip == nil ? 0 : max(leading, trailing) }
    }

    static let headerHeight: CGFloat = 52
    /// Less room than this under the picture isn't worth a trackpad.
    static let leastDeck: CGFloat = 220
    static let leastPad: CGFloat = 104
    static let gap: CGFloat = 10

    /// `fold`: where the device is bent right now. `keyboard`: how far up it comes, from the bottom edge.
    /// `padOnly`: the computer's own screen is in sight, so there's no picture here.
    /// `aside`: the controls have the strip at the side, so there's no header and no row of buttons.
    /// `bare`: they're hidden, and the picture may have the strip too.
    /// `fill`: the picture as large as makes sense, even if not all of it shows at once.
    static func of(_ size: CGSize, edges: Edges, aspect: CGFloat, fold: CGRect? = nil, keyboard: CGFloat = 0, fill: Bool = false, padOnly: Bool = false, aside: Bool = false, bare: Bool = false) -> Arrangement {
        let whole = CGRect(origin: .zero, size: size)
        let left = edges.leading, width = size.width - edges.leading - edges.trailing
        let top = aside ? max(edges.top, gap) : edges.top + headerHeight
        let header = aside ? nil : CGRect(x: left, y: edges.top, width: width, height: headerHeight)
        let foot = size.height - max(edges.bottom, gap)
        let free = keyboard > 0 ? size.height - keyboard - gap : foot

        if padOnly {
            let start = aside ? top : top + gap
            let under = CGRect(x: left, y: start, width: width, height: max(0, free - start))
            return Arrangement(
                picture: CGRect(x: left, y: top, width: width, height: 0),
                header: header,
                deck: under, buttons: !aside && keyboard == 0 && under.height > leastDeck, centre: under
            )
        }

        // Bent like a laptop: the screen stands up, the trackpad lies in front of it.
        if let fold, fold.width >= fold.height, fold.minY > top + 80, foot - fold.maxY > leastPad {
            let picture = CGRect(x: left, y: top, width: width, height: fold.minY - top)
            let under = CGRect(x: left, y: fold.maxY + gap, width: width, height: free - fold.maxY - gap)
            return Arrangement(
                picture: picture,
                header: header,
                deck: under.height >= leastPad ? under : nil,
                buttons: !aside && keyboard == 0,
                covered: max(0, picture.maxY - free),
                centre: picture
            )
        }

        let fitted = width / max(0.1, aspect)
        // Whether there's room is asked without the keyboard: nothing jumps when it comes up.
        if foot - top - fitted - gap >= leastDeck {
            let room = free - top
            let most = keyboard > 0 ? room : room - leastDeck - gap
            var height = min(fill ? max(fitted, (foot - top) * 0.56) : fitted, most)
            var under = room - height - gap
            if under < leastPad {
                // The keyboard took it: all that's left is the picture's.
                height = room
                under = 0
            }
            return Arrangement(
                picture: CGRect(x: left, y: top, width: width, height: height),
                header: header,
                deck: under > 0 ? CGRect(x: left, y: top + height + gap, width: width, height: under) : nil,
                buttons: !aside && keyboard == 0,
                centre: CGRect(x: left, y: edges.top, width: width, height: free - edges.top)
            )
        }

        // The picture has it all. Bent like a book it stays across both halves; only what's read or tapped keeps clear.
        var centre = CGRect(x: left, y: edges.top, width: width, height: free - edges.top)
        if let fold, fold.height > fold.width, fold.minX > left + 200, left + width - fold.maxX > 200 {
            centre = CGRect(x: fold.maxX, y: centre.minY, width: left + width - fold.maxX, height: centre.height)
        }
        var picture = whole
        if aside, !bare {
            picture.size.width -= edges.stripWidth
            if edges.strip == .leading { picture.origin.x = edges.leading }
        }
        return Arrangement(picture: picture, covered: keyboard, centre: centre)
    }
}
