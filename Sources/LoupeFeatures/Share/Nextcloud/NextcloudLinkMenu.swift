import Foundation
import ImageIO
import LoupeCore
import LoupeIndex

/// Share ▸ Nextcloud Link.
extension Nextcloud {
    typealias File = (url: URL, kind: VersionKind, rotation: Int?)

    /// A file that hasn't come to the server for so long isn't waited for.
    private static let syncTimeout: TimeInterval = 2 * 60

    /// A sidebar item's Nextcloud Link menu: a link to all its photos, which `selection` reads once one is picked. Nil
    /// while not connected, or when links are turned off and there is no folder for private ones.
    public func menuEntry(
        forAlbum title: String, isEmpty: Bool, exportingTo directory: URL = SharePreferences.defaultOutputDirectory,
        selection: @escaping @MainActor () async throws -> ActionSelection
    ) -> ActionMenuEntry? {
        guard account != nil else { return nil }
        let children = copyEntries(note: { _ in "" }) { size, kind, context in
            try await self.shareCopies(
                album: title, size: size, kind, exportingTo: directory, context
            ) { ShareAction.files(for: try await selection()) }
        }
        return children.isEmpty ? nil : ActionMenuEntry(
            id: "share.nextcloud", title: "Nextcloud Link", isEnabled: !isEmpty, children: children)
    }

    /// A link to a new copy that Loupe uploads.
    private enum Kind: String {
        case `public`, password
        /// Not a share, but the address of a copy in `privateFolder`.
        case `private`

        var title: String {
            switch self {
            case .public: "Public Link"
            case .password: "Link with Password"
            case .private: "Private Link"
            }
        }
    }

    /// The kinds of links with their sizes: as far as the server allows them, and private ones if there is a folder.
    /// `note` is for originals, by whether the location is removed.
    private func copyEntries(
        note: (_ removeLocation: Bool) -> String,
        share: @escaping @MainActor (CloudFolder.Size, Kind, any ActionContext) async throws -> Void
    ) -> [ActionMenuEntry] {
        let rules = rules ?? LinkRules()
        var kinds: [Kind] = rules.publicLinks ? (rules.passwordRequired ? [.password] : [.public, .password]) : []
        if privateFolder != nil { kinds.append(.private) }
        return kinds.map { kind in
            let note = note(kind == .private ? privateFolder?.removeLocation ?? true : true)
            return ActionMenuEntry(id: "share.nextcloud.\(kind.rawValue)", title: kind.title, children: CloudFolder.Size.allCases.map { size in
                ActionMenuEntry(
                    id: "share.nextcloud.\(kind.rawValue).\(size.rawValue)",
                    title: size.title + (kind == .password ? "…" : "") + (size == .original ? note : "")
                ) { context in try await share(size, kind, context) }
            })
        }
    }

    /// Nil while not connected, or when there is nothing to offer.
    func menuEntry(for files: [File], folders: [CloudFolder], sender: CloudFolderSender, defaults: any PreferenceStore) -> ActionMenuEntry? {
        guard account != nil else { return nil }
        var children = copyEntries(note: { OriginalExporter.note(files, removeLocation: $0) }) { size, kind, context in
            try await self.shareCopies(
                album: nil, size: size, kind, exportingTo: sender.outputDirectory, context) { files }
        }
        // Without a folder for private links, they go through the saved cloud folders.
        let synced = privateFolder == nil ? folders.filter { Self.serverPath(of: $0.path) != nil } : []
        func privateEntry(_ folder: CloudFolder, id: String, title: String) -> ActionMenuEntry {
            ActionMenuEntry(id: id, title: title) { context in
                // The settings as they are now, as for the cloud folders themselves.
                let folder = CloudFolders.all(in: defaults).first { $0.id == folder.id } ?? folder
                try await self.linkPrivately(files, through: folder, sender, context)
            }
        }
        if synced.count == 1 {
            children.append(privateEntry(synced[0], id: "share.nextcloud.private", title: "Private Link"))
        } else if synced.count > 1 {
            children.append(ActionMenuEntry(id: "share.nextcloud.private", title: "Private Link", children: synced.map {
                privateEntry($0, id: "share.nextcloud.private.\($0.path)", title: $0.title)
            }))
        }
        let links = self.links
        if !links.isEmpty {
            children.append(ActionMenuEntry(id: "share.nextcloud.links", title: "Shared Links", children: links.prefix(15).map(linkEntry) + [
                ActionMenuEntry(id: "share.nextcloud.links.all", title: "All Links…") { $0.showSharingSettings() },
            ]))
        }
        return children.isEmpty ? nil : ActionMenuEntry(id: "share.nextcloud", title: "Nextcloud Link", children: children)
    }

    private func linkEntry(_ link: NextcloudLink) -> ActionMenuEntry {
        let id = "share.nextcloud.links.\(link.id)"
        let copy = ActionMenuEntry(id: id + ".copy", title: "Copy Link") { $0.copyLink(link.url, notice: "Link copied.") }
        if link.isPrivateLink {
            return ActionMenuEntry(id: id, title: link.name + " (private)", children: [
                copy,
                ActionMenuEntry(id: id + ".delete", title: "Delete Copy…") { try await self.stopSharingAndDeleteCopy(link, $0) },
            ])
        }
        var children = [
            copy,
            ActionMenuEntry(id: id + ".stop", title: "Stop Sharing") { context in
                try await self.stopSharing(link)
                context.log("Stopped sharing \(link.name)")
                context.notifyBriefly("Link removed")
            },
        ]
        if link.canDeleteCopy {
            children.append(ActionMenuEntry(id: id + ".delete", title: "Stop Sharing and Delete Copy…") { context in
                try await self.stopSharingAndDeleteCopy(link, context)
            })
        }
        return ActionMenuEntry(id: id, title: link.name, systemImage: link.hasPassword ? "lock" : nil, children: children)
    }

    // MARK: Links to new copies

    /// `album`: share all of an album's photos, in a folder with its name; nil for selected photos.
    private func shareCopies(
        album: String?, size: CloudFolder.Size, _ kind: Kind, exportingTo directory: URL, _ context: any ActionContext,
        files load: @escaping @MainActor () async throws -> [File]
    ) async throws {
        try await makeLink(context) {
            guard let api = self.api else { throw NextcloudError.notConnected }
            var rules = LinkRules()
            let target: Target
            if kind == .private {
                guard let folder = self.privateFolder else { throw NextcloudError.notInNextcloud }
                target = Target(folder: folder.path, isChosen: true, isPrivate: true, removeLocation: folder.removeLocation)
            } else {
                rules = try await self.currentRules()
                guard rules.publicLinks else { throw NextcloudError.linksOff }
                guard kind == .password || !rules.passwordRequired else { throw NextcloudError.passwordRequired }
                target = Target(folder: self.sharesFolder, isChosen: self.chosenSharesFolder != nil)
            }
            // A chosen folder is never made or replaced by another: that could be on the wrong disk.
            if target.isChosen, try await api.info(target.folder)?.isFolder != true {
                throw NextcloudError.sharesFolderMissing(target.folder)
            }
            let files = try await load()
            guard !files.isEmpty else { throw NextcloudError.nothingToShare(album ?? "the selection") }
            var protection: LinkPassword?
            if kind == .password {
                protection = await context.askLinkPassword(maxDays: rules.maxDays, problem: nil)
                guard let protection, !protection.password.isEmpty else { return }
            }
            guard await Self.confirm(files, album: album, size: size, kind, target, context) else { return }

            guard let copy = try await self.upload(files, size, album: album, to: target, api, exportingTo: directory, context) else { return }
            if kind == .private {
                if Task.isCancelled { throw NextcloudError.cancelled(folder: copy.folder) }
                return try self.linkPrivately(to: copy, api, context)
            }
            // From here on it can't be cancelled: the link could be there without Loupe knowing it.
            self.progress = LinkProgress(text: "Making the link…", canCancel: false)
            if Task.isCancelled { throw NextcloudError.cancelled(folder: copy.folder) }
            try await self.link(to: copy, protection, rules, api, context)
        }
    }

    /// Where copies go, and how.
    private struct Target {
        var folder: String
        /// By the user, so it has to be there; the default one is made.
        var isChosen: Bool
        var isPrivate = false
        var removeLocation = true
    }

    /// One question for everything there is to ask: an album's number of photos, and locations that stay although they
    /// should be removed.
    private static func confirm(
        _ files: [File], album: String?, size: CloudFolder.Size, _ kind: Kind, _ target: Target, _ context: any ActionContext
    ) async -> Bool {
        let keeping = target.removeLocation ? files.filter { keepsLocation($0, size: size) } : []
        let viewers = switch kind {
        case .public: "Anyone with the link"
        case .password: "Anyone with the link and the password"
        case .private: "Everyone who can open “\(target.folder)” in Nextcloud"
        }
        let why = "Loupe can't remove the location from videos, or from originals such as HEIC and RAW."
        let instead = "For photos, High Quality and Small remove it."
        if let album {
            return await context.confirm(
                "Share \(photos(files.count)) from \(album)?",
                detail: "\(viewers) can see them. Photos added later aren't included."
                    + (target.removeLocation ? "" : " Locations aren't removed, as set in Settings.")
                    + (keeping.isEmpty ? "" : "\n\n\(keeping.count.formatted()) of them \(keeping.count == 1 ? "keeps its" : "keep their") "
                        + "location, if the camera saved it. \(why) \(instead)"),
                button: "Share")
        }
        if keeping.isEmpty { return true }
        return await context.confirm(
            keeping.count == 1 ? "Share \(keeping[0].url.lastPathComponent) with its location?"
                : "Share \(keeping.count) files with their location?",
            detail: "\(why) \(kind == .private ? viewers : "Anyone with the link") can see where they were taken, if the camera saved it. \(instead)",
            button: "Share")
    }

    private static func photos(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count.formatted()) photos" }

    private func link(
        to copy: Uploaded, _ protection: LinkPassword?, _ rules: LinkRules, _ api: NextcloudAPI, _ context: any ActionContext
    ) async throws {
        var protection = protection
        var share: NextcloudAPI.Share?
        while share == nil {
            do {
                share = try await api.createShare(path: copy.path, password: protection?.password, endDate: protection?.endDate)
            } catch NextcloudError.refused(let status, let message) where protection != nil {
                // Most likely the password is too weak, or the date too late: ask again, the photos are up already.
                progress = nil
                let next = await context.askLinkPassword(maxDays: rules.maxDays, problem: message)
                guard let next, !next.password.isEmpty else {
                    throw NextcloudError.notLinked(
                        reason: NextcloudError.refused(status: status, message: message).localizedDescription, folder: copy.folder)
                }
                protection = next
            } catch {
                throw NextcloudError.notLinked(reason: error.localizedDescription, folder: copy.folder)
            }
        }
        guard let share else { return }
        let name = (copy.path as NSString).lastPathComponent
        context.copyLink(share.url, notice: "Link copied." + (share.expires.map {
            " It works until \($0.formatted(date: .abbreviated, time: .omitted))."
        } ?? ""))
        context.log("\(protection != nil ? "Link with password" : "Public link") made for \(name) and copied")
        do {
            try add(NextcloudLink(
                id: share.id, name: name, url: share.url, hasPassword: protection != nil, created: Date(),
                expires: share.expires, owner: Self.owner(api.account), copy: copy.record))
        } catch {
            context.present(NextcloudError.notListed(reason: error.localizedDescription))
        }
    }

    /// No share is made: the address opens the copy for those who can open the folder it is in.
    private func linkPrivately(to copy: Uploaded, _ api: NextcloudAPI, _ context: any ActionContext) throws {
        guard let record = copy.record else {
            throw NextcloudError.notLinked(reason: NextcloudError.unexpectedAnswer.localizedDescription, folder: copy.folder)
        }
        let name = (copy.path as NSString).lastPathComponent
        let url = "\(api.account.server)/index.php/f/\(record.id)"
        context.copyLink(url, notice: "Private link copied.")
        context.log("Private link made for \(name) and copied")
        do {
            try add(NextcloudLink(
                id: "f" + record.id, name: name, url: url, hasPassword: false, created: Date(), owner: Self.owner(api.account),
                copy: record, isPrivate: true))  // "f": not the id of a share
        } catch {
            context.present(NextcloudError.notListed(reason: error.localizedDescription))
        }
    }

    /// What to share: the one file, or a new folder with all of them.
    private struct Uploaded {
        var path: String
        /// Where the files are.
        var folder: String
        /// Nil if the server didn't say what its id is; such a copy can't be deleted from Loupe.
        var record: NextcloudLink.Copy?
    }

    /// Exports and uploads one file after the other, so that they never all need space on this Mac. Files that fail are
    /// left out if the user agrees; nil if not.
    private func upload(
        _ files: [File], _ size: CloudFolder.Size, album: String?, to target: Target, _ api: NextcloudAPI, exportingTo directory: URL,
        _ context: any ActionContext
    ) async throws -> Uploaded? {
        let makesFolder = album != nil || files.count > 1
        var folder = target.folder
        var folderID: String?
        var isReady = false
        var uploaded: [NextcloudLink.Copy.File] = []
        var failed = 0, firstFailure: (name: String, reason: String)?
        /// Files in a row that failed because there was no connection.
        var offline = 0
        /// The next number to try per name, so a file isn't sent only to learn that its name is taken.
        var numbers: [String: Int] = [:]
        context.log("Uploading \(Self.photos(files.count)) to \(folder) on Nextcloud")
        for (i, file) in files.enumerated() {
            let name = file.url.lastPathComponent
            progress = LinkProgress(text: files.count == 1 ? "Uploading \(name) to Nextcloud…"
                : "Uploading \((i + 1).formatted()) of \(files.count.formatted()) to Nextcloud…")
            let work = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: work) }
            var isMakingFolder = false
            do {
                try Task.checkCancellation()
                let copy = try await Self.export(file, size, removeLocation: target.removeLocation, into: work)
                if !isReady {
                    isMakingFolder = true
                    if !target.isChosen { _ = try await api.makeFolder(folder) }
                    if makesFolder {
                        folder = try await makeNewFolder(named: album ?? "Photos", in: folder, api)
                        // A private link is made of this id, so find out before everything is uploaded.
                        do { folderID = try await api.info(folder)?.id } catch where !target.isPrivate {}
                        if target.isPrivate, folderID == nil { throw NextcloudError.unexpectedAnswer }
                    }
                    (isReady, isMakingFolder) = (true, false)
                }
                let key = copy.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
                let (item, number) = try await api.upload(
                    copy, to: folder, from: numbers[key, default: 1], isOurs: makesFolder, time: time)
                numbers[key] = number + 1
                uploaded.append(.init(name: CloudFolderSender.numbered(copy, number), id: item.id, size: item.size))
                offline = 0
            } catch {
                let stays = uploaded.isEmpty ? nil : folder
                if Task.isCancelled { throw NextcloudError.cancelled(folder: stays) }
                var isFatal = isMakingFolder
                switch error as? NextcloudError {
                case .signedOut, .http(507): isFatal = true
                default: break
                }
                if isFatal { throw NextcloudError.notUploaded(name, reason: error.localizedDescription, folder: stays) }
                failed += 1
                if firstFailure == nil { firstFailure = (name, error.localizedDescription) }
                offline = error is URLError ? offline + 1 : 0
                if offline == 3 {  // don't go through all the others
                    failed += files.count - i - 1
                    break
                }
            }
        }
        if let firstFailure {
            guard !uploaded.isEmpty else {
                throw NextcloudError.notUploaded(firstFailure.name, reason: firstFailure.reason, folder: nil)
            }
            let summary = "\(failed.formatted()) of \(files.count.formatted()) photos couldn't be uploaded."
            let first = "\(firstFailure.name): \(firstFailure.reason)"
            context.log(summary + " " + first)
            progress = nil
            guard await context.confirm(summary + " Share the rest?", detail: first, button: "Share") else {
                say(NextcloudError.cancelled(folder: folder).localizedDescription, context)
                return nil
            }
        }
        guard makesFolder else {
            let file = uploaded[0], path = folder + "/" + file.name
            return Uploaded(path: path, folder: folder, record: .init(path: path, id: file.id, isFolder: false, files: [file]))
        }
        return Uploaded(path: folder, folder: folder, record: folderID.map { .init(path: folder, id: $0, isFolder: true, files: uploaded) })
    }

    /// "Trip 2026-12-15", or with a number if that is there already: making a folder fails then.
    private func makeNewFolder(named title: String, in parent: String, _ api: NextcloudAPI) async throws -> String {
        let day = time.now().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        for number in 1...1000 {
            let path = "\(parent)/\(Self.folderName(for: title)) \(day)" + (number > 1 ? " (\(number))" : "")
            if try await api.makeFolder(path) { return path }
        }
        throw NextcloudError.http(405)
    }

    nonisolated private static func isVideo(_ file: File) -> Bool {
        MediaClassifier.baseKind(forExtension: file.url.pathExtension) == .video
    }

    /// Videos in any size, and originals whose format Loupe can't change: `confirm` asks before these are shared.
    nonisolated private static func keepsLocation(_ file: File, size: CloudFolder.Size) -> Bool {
        isVideo(file) || (size == .original && !OriginalExporter.canStripLocation(file.url))
    }

    /// Without a location, unless `keepsLocation` or it isn't to be removed. An original in which one is still found (a place name) becomes a
    /// High Quality JPEG.
    @concurrent private static func export(
        _ file: File, _ size: CloudFolder.Size, removeLocation: Bool, into directory: URL
    ) async throws -> URL {
        func export(_ exporter: any ShareExporter) throws -> URL {
            let copy = try exporter.export(
                file.url, kind: file.kind, rotation: file.rotation, removeLocation: removeLocation, into: directory)
            // A photo locked in Finder exports as a locked copy, which couldn't be removed.
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy.path)
            return copy
        }
        if keepsLocation(file, size: size) { return try export(OriginalExporter()) }
        if size == .original {
            let copy = try export(OriginalExporter())
            if !removeLocation || !hasLocation(copy) { return copy }
        }
        let copy = try export(size == .small ? JPEGExporter.small : .highQuality)
        guard !removeLocation || !hasLocation(copy) else { throw ShareExportError.cannotRemoveLocation(file.url) }
        return copy
    }

    /// GPS or a place name, in EXIF, IPTC or XMP (ImageIO reports them all as XMP). Unreadable counts as yes.
    nonisolated private static func hasLocation(_ file: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return true }
        if properties[kCGImagePropertyGPSDictionary] != nil { return true }
        if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any],
            JPEGExporter.iptcLocationKeys.contains(where: { iptc[$0] != nil }) { return true }
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return false }
        let places: Set = ["City", "State", "Country", "CountryCode", "Location", "LocationCreated", "LocationShown"]
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { _, tag in
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            found = name.hasPrefix("GPS") || places.contains(name)
            return !found
        }
        return found
    }

    // MARK: Private links through a saved cloud folder

    /// The folder's path on the server, assuming the Nextcloud app syncs the whole account (as it does in
    /// `CloudStorage/Nextcloud-…`); nil for other folders. `linkPrivately` checks the assumption.
    static func serverPath(of path: String) -> String? {
        let parts = URL(fileURLWithPath: path).pathComponents
        guard let i = parts.firstIndex(of: "CloudStorage"), i + 1 < parts.count, parts[i + 1].hasPrefix("Nextcloud-")
        else { return nil }
        return parts[(i + 2)...].joined(separator: "/")
    }

    /// Copies the files to the folder, waits until the Nextcloud app has uploaded them, and links to them there.
    private func linkPrivately(
        _ files: [File], through folder: CloudFolder, _ sender: CloudFolderSender, _ context: any ActionContext
    ) async throws {
        try await makeLink(context) {
            guard let api = self.api else { throw NextcloudError.notConnected }
            self.progress = LinkProgress(text: "Copying to \(folder.title)…")
            let report = try await sender.send(files, to: folder, libraryRoot: context.libraryRoot)
            if report.failed > 0 { throw NextcloudError.notUploaded("a photo", reason: report.firstFailure ?? "", folder: nil) }
            context.log("Waiting for \(report.files.count == 1 ? "1 photo" : "\(report.files.count) photos") in \(folder.title) to reach Nextcloud")
            self.progress = LinkProgress(text: "Waiting for the Nextcloud app to upload…")
            var links: [String] = []
            do {
                for file in report.files {
                    links.append("\(api.account.server)/index.php/f/\(try await self.syncedID(of: file, api))")
                }
            } catch where Task.isCancelled {
                throw NextcloudError.cancelled(folder: folder.title)
            }
            context.copyLink(links.joined(separator: "\n"), notice: links.count == 1 ? "Private link copied." : "\(links.count) private links copied.")
            context.log("Private \(links.count == 1 ? "link" : "links") copied for \(links.count == 1 ? "1 photo" : "\(links.count) photos")")
        }
    }

    /// The file's id on the server, once the Nextcloud app has uploaded it.
    private func syncedID(of file: URL, _ api: NextcloudAPI) async throws -> String {
        guard let path = Self.serverPath(of: file.path), let size = FileHash.stamp(file)?.size else {
            throw NextcloudError.notSynced(file.lastPathComponent)
        }
        let deadline = time.now() + Self.syncTimeout
        while true {
            // The same size, or it is another file, an older one, or still on its way.
            if let there = try await api.info(path), there.size == size { return there.id }
            guard time.now() < deadline else { throw NextcloudError.notSynced(file.lastPathComponent) }
            try await time.sleep(.seconds(3))
        }
    }
}
