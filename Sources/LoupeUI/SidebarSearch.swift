import AppKit
import LoupeCore
import SwiftUI

/// The Search field at the top of the sidebar. Resting on (or clicking) its magnifying glass lists the filters it
/// understands; below it, words it didn't understand, a stray `|` and, once it has filters, Save as Smart Album….
struct SidebarSearch: View {
    @Bindable var model: AppModel
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let showsHelp: State<Bool>

    init(model: AppModel) {
        self.model = model
        showsHelp = State(initialValue: false)
    }

    var body: some View {
        let search = SearchFilters.parse(model.query.searchText)
        VStack(alignment: .leading, spacing: 4) {
            SearchFieldView(text: $model.query.searchText) { showsHelp.wrappedValue = true }
                .frame(height: 22)
                .popover(
                    isPresented: showsHelp.projectedValue,
                    attachmentAnchor: .rect(.rect(CGRect(x: 0, y: 0, width: 24, height: 22))), arrowEdge: .bottom
                ) {
                    SearchHelp { model.query.searchText = SearchHelp.inserting($0, into: model.query.searchText) }
                }
            if !search.unrecognized.isEmpty {
                Label(
                    "Not a filter: \(search.unrecognized.joined(separator: ", ")). Searched as text.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Rest on the magnifying glass to see the filters")
            }
            if SearchFilters.hasStrayBar(model.query.searchText) {
                Label("A “|” with nothing on one side is left out.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Rest on the magnifying glass to see the filters")
            }
            if !search.rules.isEmpty {
                let unsavable = SmartAlbumEditing.unsavable(model.query.searchText)
                Button("Save as Smart Album…") { model.saveSearchAsSmartAlbum() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(!model.canMakeSmartAlbum || unsavable != nil)
                    .help(unsavable ?? "")
            }
        }
    }
}

/// An `NSSearchField` that reports resting on its magnifying glass (after a moment) or clicking it.
private struct SearchFieldView: NSViewRepresentable {
    @Binding var text: String
    let showHelp: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> GlassSearchField {
        let field = GlassSearchField()
        field.placeholderString = "Search"
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        if let glass = (field.cell as? NSSearchFieldCell)?.searchButtonCell {
            glass.target = field
            glass.action = #selector(GlassSearchField.showGlass)
        }
        return field
    }

    func updateNSView(_ field: GlassSearchField, context: Context) {
        context.coordinator.text = $text
        field.onGlass = showHelp
        if field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func changed(_ sender: NSSearchField) {
            if text.wrappedValue != sender.stringValue { text.wrappedValue = sender.stringValue }
        }
    }
}

final class GlassSearchField: NSSearchField {
    var onGlass: (() -> Void)?
    private var glassArea: NSTrackingArea?
    static let hoverDelay: TimeInterval = 0.5

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let glassArea { removeTrackingArea(glassArea) }
        let rect = (cell as? NSSearchFieldCell)?.searchButtonRect(forBounds: bounds) ?? .zero
        let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        glassArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === glassArea else { return super.mouseEntered(with: event) }
        perform(#selector(showGlass), with: nil, afterDelay: Self.hoverDelay)
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === glassArea else { return super.mouseExited(with: event) }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showGlass), object: nil)
    }

    @objc func showGlass() { onGlass?() }
}

/// Every filter with an example; clicking an example adds it to the search.
struct SearchHelp: View {
    let insert: (String) -> Void

    struct Example: Hashable {
        var text: String
        var meaning: String
    }

    static let sections: [(title: String, examples: [Example])] = [
        ("Dates (day.month.year, or 2026-09-01)", [
            Example(text: "1.9.2026", meaning: "on that day"),
            Example(text: "9.2026", meaning: "in that month"),
            Example(text: "2026", meaning: "in that year"),
            Example(text: ">1.9.2026", meaning: "from that day on"),
            Example(text: "<15.9.2026", meaning: "up to that day"),
            Example(text: "1.9.2026-15.9.2026", meaning: "from, through (also – or ..)"),
        ]),
        ("Details", [
            Example(text: "camera:sony", meaning: "camera model contains"),
            Example(text: "lens:50mm", meaning: "lens model contains"),
            Example(text: "name:IMG_", meaning: "file name contains"),
            Example(text: "tag:work", meaning: "has the tag"),
            Example(text: "album:\"Iceland 2026\"", meaning: "in the album (quotes for spaces)"),
            Example(text: "person:Anna", meaning: "shows a person named in People"),
        ]),
        ("Rating", [
            Example(text: "rating:4", meaning: "exactly four stars"),
            Example(text: "rating:4+", meaning: "four stars or more"),
            Example(text: "rating:<3", meaning: "fewer than three stars"),
        ]),
        ("Kind", [
            Example(text: "fav", meaning: "favorites"),
            Example(text: "edited", meaning: "edited photos"),
            Example(text: "raw", meaning: "with a RAW file"),
            Example(text: "video", meaning: "videos"),
            Example(text: "pano", meaning: "panoramas"),
        ]),
        ("Either", [
            Example(text: "fav | edited", meaning: "either one (a space means both)"),
        ]),
        ("Leave out", [
            Example(text: "-raw", meaning: "a minus turns any filter around"),
            Example(text: "-tag:work", meaning: "without the tag"),
        ]),
    ]

    /// `example` added after what's typed, a space between.
    static func inserting(_ example: String, into text: String) -> String {
        if text.isEmpty || text.last?.isWhitespace == true { return text + example }
        return text + " " + example
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                "Other words are looked for in names, folders, cameras, lenses, tags and albums. Everything must match, "
                    + "or everything on one side of a “|”."
            )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Self.sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 3) {
                    Text(section.title).font(.headline)
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                        ForEach(section.examples, id: \.self) { example in
                            GridRow {
                                Button(example.text) { insert(example.text) }
                                    .buttonStyle(.link)
                                    .font(.body.monospaced())
                                    .help("Add to the search")
                                Text(example.meaning).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 400)
    }
}
