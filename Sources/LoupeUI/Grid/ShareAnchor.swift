import AppKit

/// Where the macOS share window opens from the grid: at the shared photo, below it if there is room, else above.
struct ShareAnchor {
    let view: NSView
    let rect: CGRect
    let edge: NSRectEdge

    /// A photo as drawn, in its view's coordinates.
    struct Tile: Equatable {
        var id: Int64
        var frame: CGRect
    }

    /// The share window's height with its arrow (measured on macOS 27: 419 pt).
    static let room: CGFloat = 420

    /// The tile to open at, cut to its visible part: the right-clicked photo, else the focused one, else the first
    /// selected one. Only selected photos on screen count; nil when there is none. `tiles` are in grid order.
    static func tile(
        among tiles: [Tile], visible: CGRect, clicked: Int64?, focused: Int64?, selection: Set<Int64>
    ) -> Tile? {
        let shown = tiles.compactMap { tile -> Tile? in
            let part = tile.frame.intersection(visible)
            return selection.contains(tile.id) && !part.isEmpty ? Tile(id: tile.id, frame: part) : nil
        }
        return shown.first { $0.id == clicked } ?? shown.first { $0.id == focused } ?? shown.first
    }

    /// Below `rect` (in screen coordinates, as `screen`) if `room` fits there, else above, else the larger side.
    /// The edge is in the view's own coordinates: in a flipped view the bottom one is `maxY`.
    static func edge(
        for rect: CGRect, on screen: CGRect, inFlippedView isFlipped: Bool, room: CGFloat = room
    ) -> NSRectEdge {
        let below = rect.minY - screen.minY, above = screen.maxY - rect.maxY
        let opensBelow = below >= room || (above < room && below >= above)
        return opensBelow == isFlipped ? .maxY : .minY
    }
}
