import AppKit
import Testing
@testable import LoupeUI

@MainActor @Suite struct ShareAnchorTests {
    private let screen = CGRect(x: 0, y: 50, width: 1600, height: 1000)  // y grows upwards; the Dock is below 50

    private func edge(y: CGFloat, height: CGFloat = 100, flipped: Bool = true) -> NSRectEdge {
        ShareAnchor.edge(
            for: CGRect(x: 700, y: y, width: 100, height: height), on: screen, inFlippedView: flipped, room: 420)
    }

    @Test func opensBelowWhenThereIsRoom() {
        // In a flipped view maxY is the bottom edge.
        #expect(edge(y: 800) == .maxY)
        #expect(edge(y: 470) == .maxY)  // exactly enough
        #expect(edge(y: 500) == .maxY)  // room on both sides: still below
    }

    @Test func opensAboveWhenOnlyThereIsRoom() {
        #expect(edge(y: 469) == .minY)
        #expect(edge(y: 60) == .minY)
    }

    @Test func opensOnTheLargerSideWhenNeitherHasRoom() {
        #expect(edge(y: 350, height: 600) == .maxY)  // 300 below, 100 above
        #expect(edge(y: 150, height: 600) == .minY)  // 100 below, 300 above
        #expect(edge(y: 250, height: 600) == .maxY)  // the same: below
    }

    @Test func edgesSwapInAnUnflippedView() {
        #expect(edge(y: 800, flipped: false) == .minY)
        #expect(edge(y: 60, flipped: false) == .maxY)
    }

    private func tile(_ id: Int64, y: CGFloat) -> ShareAnchor.Tile {
        .init(id: id, frame: CGRect(x: 0, y: y, width: 100, height: 100))
    }
    private let visible = CGRect(x: 0, y: 1000, width: 500, height: 500)

    private func choose(
        _ tiles: [ShareAnchor.Tile], clicked: Int64? = nil, focused: Int64? = nil, selection: Set<Int64>
    ) -> ShareAnchor.Tile? {
        ShareAnchor.tile(among: tiles, visible: visible, clicked: clicked, focused: focused, selection: selection)
    }

    @Test func clickedThenFocusedThenFirstSelected() {
        let tiles = (1...4).map { tile($0, y: 900 + CGFloat($0) * 100) }
        #expect(choose(tiles, clicked: 4, focused: 3, selection: [2, 3, 4])?.id == 4)
        #expect(choose(tiles, focused: 3, selection: [2, 3, 4])?.id == 3)
        #expect(choose(tiles, selection: [2, 3, 4])?.id == 2)
        #expect(choose(tiles, focused: 1, selection: [2, 3])?.id == 2)  // focused, but no longer selected
    }

    @Test func photosOutOfViewOrGoneAreSkipped() {
        let tiles = [tile(1, y: 800), tile(2, y: 1200), tile(3, y: 1500)]
        #expect(choose(tiles, clicked: 1, focused: 3, selection: [1, 2, 3])?.id == 2)
        #expect(choose(tiles, clicked: 9, selection: [2, 9])?.id == 2)
        #expect(choose(tiles, clicked: 1, focused: 3, selection: [1, 3]) == nil)
        #expect(choose(tiles, selection: []) == nil)
    }

    @Test func partlyVisibleTileGivesItsVisiblePart() {
        #expect(choose([tile(1, y: 930)], selection: [1])?.frame == CGRect(x: 0, y: 1000, width: 100, height: 30))
        #expect(choose([tile(1, y: 1460)], selection: [1])?.frame == CGRect(x: 0, y: 1460, width: 100, height: 40))
    }

    @Test func mosaicGivesTheTilesOnScreen() {
        let scrollView = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 100))
        let mosaic = MosaicView()
        scrollView.documentView = mosaic
        mosaic.columns = 20
        mosaic.photos = (0..<400).map { .init(id: $0, file: nil, kind: .jpeg, rotation: nil, date: nil) }
        mosaic.relayout(width: 400)
        mosaic.scroll(toTop: 100)  // the sixth row
        let tiles = mosaic.visibleTiles
        #expect(tiles.first == .init(id: 100, frame: CGRect(x: 0, y: 100, width: 20, height: 20)))
        #expect(tiles.contains { $0.id == 199 })
    }
}
