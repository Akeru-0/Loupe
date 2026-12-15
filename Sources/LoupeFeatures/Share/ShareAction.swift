import Foundation
import LoupeCore

/// "Share": renders copies into a temp folder with the chosen preset, then hands them to the share sheet, or copies
/// them into one of the saved cloud folders.
public struct ShareAction: PhotoAction {
    public let id = "share"
    private let exporters: [any ShareExporter]
    private let outputDirectory: URL
    private let defaults: any PreferenceStore
    private let nextcloud: Nextcloud?

    public init(
        exporters: [any ShareExporter],
        outputDirectory: URL = SharePreferences.defaultOutputDirectory,
        defaults: any PreferenceStore = UserDefaultsStore.standard,
        nextcloud: Nextcloud? = nil
    ) {
        self.exporters = exporters
        self.outputDirectory = outputDirectory
        self.defaults = defaults
        self.nextcloud = nextcloud
    }

    /// Each file with its photo's rotation.
    static func files(for selection: ActionSelection) -> [(url: URL, kind: VersionKind, rotation: Int?)] {
        selection.targets().map { ($0.url, $0.version.kind, $0.photo?.rotation) }
    }

    @MainActor public func entries(for selection: ActionSelection) -> [ActionMenuEntry] {
        let files = Self.files(for: selection)
        guard !files.isEmpty else { return [] }
        let defaults = self.defaults
        let outputDirectory = self.outputDirectory
        let removeLocation = SharePreferences.removeLocation(in: defaults)

        func run(_ exporter: any ShareExporter, _ context: any ActionContext) throws {
            let removeLocation = SharePreferences.removeLocation(in: defaults)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            var urls: [URL] = []
            for file in files {
                do {
                    urls.append(try exporter.export(file.url, kind: file.kind, rotation: file.rotation, removeLocation: removeLocation, into: outputDirectory))
                } catch {
                    context.present(error)
                }
            }
            if !urls.isEmpty { context.share(urls) }
        }

        var children: [ActionMenuEntry] = exporters.map { exporter in
            // Formats that can't be re-muxed without re-encoding are shared as-is.
            let title = exporter.title
                + (exporter is OriginalExporter ? OriginalExporter.note(files, removeLocation: removeLocation) : "")
            return ActionMenuEntry(
                id: "share.\(exporter.id)", title: title,
                isEnabled: files.allSatisfy { exporter.canExport($0.kind) }
            ) { context in try run(exporter, context) }
        }
        let sender = CloudFolderSender(exporters: exporters, outputDirectory: outputDirectory)
        let folders = CloudFolders.all(in: defaults)
        if let links = nextcloud?.menuEntry(for: files, folders: folders, sender: sender, defaults: defaults) {
            children.append(links)
        }
        for folder in folders {
            let sizes = CloudFolder.Size.allCases.map { size in
                var sized = folder
                sized.size = size
                let keepsLocation = folder.removeLocation && files.contains {
                    sender.exporter(for: $0.kind, folder: sized) is OriginalExporter && !OriginalExporter.canStripLocation($0.url)
                }
                return ActionMenuEntry(
                    id: "share.cloud.\(folder.path).\(size.rawValue)", title: size.title + (keepsLocation ? " (location kept)" : ""),
                    systemImage: size == folder.size ? "checkmark" : nil
                ) { context in
                    // The other settings as they are now: the viewer keeps its entries while Settings can change them.
                    var folder = CloudFolders.all(in: defaults).first { $0.id == folder.id } ?? folder
                    if folder.size != size {
                        folder.size = size
                        CloudFolders.update(folder, in: defaults)
                        context.cloudFoldersChanged()
                    }
                    let report = try await sender.send(files, to: folder, libraryRoot: context.libraryRoot)
                    if report.copied + report.skipped > 0 {
                        context.log("\(Self.photos(report.copied)) copied to \(folder.title)"
                            + (report.skipped > 0 ? ", \(report.skipped) already there" : ""))
                    }
                    if report.failed > 0 { context.present(CloudSendFailure(folder: folder, report: report)) }
                }
            }
            children.append(ActionMenuEntry(id: "share.cloud.\(folder.path)", title: folder.title, children: sizes))
        }
        children.append(ActionMenuEntry(id: "share.cloud.add", title: "Add Folder…") { context in
            await context.addCloudFolder()
        })
        // For the sizes at the top; links always remove it, and each cloud folder has its own setting.
        children.append(ActionMenuEntry(
            id: "share.removeLocation", title: "Remove Location",
            systemImage: removeLocation ? "checkmark" : nil
        ) { _ in SharePreferences.setRemoveLocation(!SharePreferences.removeLocation(in: defaults), in: defaults) })

        return [ActionMenuEntry(id: "share", title: "Share", systemImage: "square.and.arrow.up", children: children)]
    }

    fileprivate static func photos(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }
}

/// Some photos didn't get into a cloud folder: how many, and why the first one didn't.
private struct CloudSendFailure: LocalizedError {
    let folder: CloudFolder
    let report: CloudSendReport

    var errorDescription: String? {
        "\(ShareAction.photos(report.failed)) couldn't be copied to \(folder.title).\n\(report.firstFailure ?? "")"
    }
}
