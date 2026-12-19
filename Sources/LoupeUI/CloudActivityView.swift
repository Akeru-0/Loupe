import AppKit
import LoupeIndex
import SwiftUI
import UniformTypeIdentifiers

/// The Cloud Activity window: what the cloud work does, a line per event, as a terminal shows it. A lazy stack draws only
/// the lines on screen, so thousands of them stay smooth, and each line is plain text that can be selected.
public struct CloudActivityView: View {
    public static let windowID = "cloud-activity"

    @Bindable var log: CloudActivityModel
    /// Whether the user is scrolling now, so that scrolling done for new lines doesn't stop the following.
    private let isUserScrolling = State(initialValue: false)

    public init(log: CloudActivityModel) { self.log = log }

    public var body: some View {
        let visible = log.visibleLines
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(visible) { line in
                        Text(line.text)
                            .foregroundStyle(Self.color(line.event.level))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
            }
            .background(Color(white: 0.09))
            .scrollContentBackground(.hidden)
            .defaultScrollAnchor(.bottom)
            .onScrollPhaseChange { _, phase in
                isUserScrolling.wrappedValue = phase == .interacting || phase == .tracking || phase == .decelerating
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 16
            } action: { _, isAtBottom in
                if isUserScrolling.wrappedValue { log.userScrolled(toBottom: isAtBottom) }
            }
            .onChange(of: visible.last?.id) { _, id in
                if log.isFollowing, let id { proxy.scrollTo(id, anchor: .bottom) }
            }
            .overlay {
                if visible.isEmpty {
                    Text(log.lines.isEmpty ? "No cloud activity yet" : "No matching lines")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.gray)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !log.isFollowing, let last = visible.last?.id {
                    Button("Jump to Latest", systemImage: "arrow.down.to.line") {
                        log.jumpToLatest()
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                    .padding(12)
                }
            }
        }
        .searchable(text: $log.filterText, placement: .toolbar, prompt: "Filter")
        .toolbar { toolbar }
        .navigationTitle("Cloud Activity")
        .frame(minWidth: 560, minHeight: 280)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Category", selection: $log.category) {
                Text("All").tag(CloudActivity.Category?.none)
                Divider()
                ForEach(CloudActivity.Category.allCases, id: \.self) { category in
                    Text(category.label.capitalized).tag(Optional(category))
                }
            }
            .help("Show one kind of event")
            Button(log.isPaused ? "Resume" : "Pause", systemImage: log.isPaused ? "play.fill" : "pause.fill") {
                log.setPaused(!log.isPaused)
            }
            .help(log.isPaused ? "Show new lines again" : "Hold the view still; new lines are still collected")
            Button("Clear", systemImage: "trash") { log.clear() }
                .help("Empty the window. The log file keeps everything.")
            Button("Copy All", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(log.visibleText, forType: .string)
            }
            .help("Copy the lines shown")
            Button("Save…", systemImage: "square.and.arrow.down", action: save)
                .help("Save the lines shown as a text file")
            Button("Show Log File", systemImage: "doc.text.magnifyingglass") {
                if let file = log.logFile { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            .disabled(log.logFile.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true)
            .help("Show cloud.log in Finder")
        }
    }

    private func save() {
        let text = log.visibleText
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Cloud Activity.txt"
        panel.allowedContentTypes = [.plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    private static func color(_ level: CloudActivity.Level) -> Color {
        switch level {
        case .info: Color(white: 0.82)
        case .success: Color(red: 0.4, green: 0.85, blue: 0.45)
        case .warning: .orange
        case .error: Color(red: 1, green: 0.38, blue: 0.35)
        }
    }
}
