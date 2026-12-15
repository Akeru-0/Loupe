import CoreGraphics
import Testing
@testable import LoupeUI

@Suite struct ViewerZoomTests {
    private func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0001 }

    @Test func endsAreFitAndMaximum() {
        let zoom = ViewerZoom(magnification: 0.25, fit: 0.25, maximum: 4)
        #expect(zoom.position == 0)
        #expect(close(zoom.magnification(at: 0), 0.25))
        #expect(close(zoom.magnification(at: 1), 4))
        #expect(ViewerZoom(magnification: 4, fit: 0.25, maximum: 4).position == 1)
        // beyond the ends: held to them
        #expect(close(zoom.magnification(at: -1), 0.25))
        #expect(close(zoom.magnification(at: 2), 4))
        #expect(ViewerZoom(magnification: 8, fit: 0.25, maximum: 4).position == 1)
        #expect(ViewerZoom(magnification: 0.1, fit: 0.25, maximum: 4).position == 0)
    }

    /// Logarithmic: fit 0.25 → max 4 is 16×, so the middle is 4× fit = 100 %.
    @Test func middleIsTheGeometricMean() {
        let zoom = ViewerZoom(magnification: 1, fit: 0.25, maximum: 4)
        #expect(close(zoom.magnification(at: 0.5), 1))
        #expect(abs(zoom.position - 0.5) < 0.0001)
    }

    @Test func positionAndMagnificationRoundTrip() {
        for fit in [0.05, 0.25, 0.8, 1] as [CGFloat] {
            for position in stride(from: 0.0, through: 1.0, by: 0.1) {
                let magnification = ViewerZoom(magnification: 1, fit: fit, maximum: 4).magnification(at: position)
                let back = ViewerZoom(magnification: magnification, fit: fit, maximum: 4).position
                #expect(abs(back - position) < 0.0001)
            }
        }
    }

    /// An image smaller than the window: fit is 100 %, the slider still spans 100 % … 400 %.
    @Test func smallImageFitsAtHundredPercent() {
        let zoom = ViewerZoom(magnification: 1, fit: 1, maximum: 4)
        #expect(zoom.position == 0)
        #expect(close(zoom.magnification(at: 0.5), 2))
        #expect(close(zoom.magnification(at: 1), 4))
    }

    /// No range to zoom in (fit ≥ maximum; can't happen as fit ≤ 1): the slider stays at fit.
    @Test func noRangeStaysAtFit() {
        let zoom = ViewerZoom(magnification: 4, fit: 4, maximum: 4)
        #expect(zoom.position == 0)
        #expect(zoom.magnification(at: 0.7) == 4)
        #expect(!zoom.canZoomIn)
        #expect(!zoom.canZoomOut)
    }

    @Test func buttonsDisabledAtTheEnds() {
        #expect(!ViewerZoom(magnification: 0.25, fit: 0.25, maximum: 4).canZoomOut)
        #expect(ViewerZoom(magnification: 0.25, fit: 0.25, maximum: 4).canZoomIn)
        #expect(ViewerZoom(magnification: 4, fit: 0.25, maximum: 4).canZoomOut)
        #expect(!ViewerZoom(magnification: 4, fit: 0.25, maximum: 4).canZoomIn)
    }
}
