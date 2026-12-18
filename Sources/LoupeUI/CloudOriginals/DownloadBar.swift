import AppKit
import LoupeIndex
import SwiftUI

/// The thin white bar over a photo whose original is being downloaded: how much is here, or a piece moving to and fro
/// while that isn't known. A dark track makes it visible on white photos. It lies over the picture and takes no room.
final class DownloadBarLayer: CALayer {
    static let height: CGFloat = 3
    private static let sweepKey = "loupe.sweep"
    private let fill = CALayer()
    private(set) var state: CloudDownloads.State?
    /// Under Reduce Motion an unknown progress is a still, half see-through bar.
    var reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var fillFrame: CGRect { fill.frame }
    var isSweeping: Bool { fill.animation(forKey: Self.sweepKey) != nil }

    override init() {
        super.init()
        let none: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "opacity": NSNull()]
        backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        masksToBounds = true
        zPosition = 9
        actions = none
        fill.actions = none
        fill.backgroundColor = NSColor.white.cgColor
        addSublayer(fill)
        isHidden = true
    }

    override init(layer: Any) { super.init(layer: layer) }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ state: CloudDownloads.State?) {
        guard state != self.state else { return }
        self.state = state
        isHidden = state == nil
        setNeedsLayout()
    }

    /// Along the bottom edge of a picture, below the badges, which end 5 points above the edge.
    static func frame(in photo: CGRect) -> CGRect {
        let inset = min(8, photo.width * 0.12)
        let height = photo.width < 56 ? 2 : height
        return CGRect(x: photo.minX + inset, y: photo.maxY - height - 1.5, width: photo.width - 2 * inset, height: height)
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        cornerRadius = bounds.height / 2
        fill.cornerRadius = bounds.height / 2
        let isUnknown = state != nil && state?.fraction == nil
        fill.opacity = isUnknown && reducesMotion ? 0.5 : 1
        guard isUnknown, !reducesMotion else {
            fill.removeAnimation(forKey: Self.sweepKey)
            fill.frame = CGRect(x: 0, y: 0, width: bounds.width * (isUnknown ? 1 : state?.fraction ?? 0), height: bounds.height)
            return
        }
        let width = bounds.width * 0.3
        let start = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        if isSweeping, fill.frame == start { return }
        fill.frame = start
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = width / 2
        sweep.toValue = bounds.width - width / 2
        sweep.duration = 1.1
        sweep.autoreverses = true
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.isRemovedOnCompletion = false
        fill.add(sweep, forKey: Self.sweepKey)
    }
}

/// The same bar in the viewer.
struct DownloadBar: NSViewRepresentable {
    var state: CloudDownloads.State

    func makeNSView(context: Context) -> NSView {
        let view = BarView()
        view.bar.show(state)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? BarView else { return }
        view.bar.show(state)
        view.setAccessibilityLabel(state.text)
    }

    private final class BarView: NSView {
        let bar = DownloadBarLayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(bar)
            setAccessibilityElement(true)
            setAccessibilityRole(.progressIndicator)
            setAccessibilityLabel("Downloading")
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            bar.frame = bounds
        }
    }
}
