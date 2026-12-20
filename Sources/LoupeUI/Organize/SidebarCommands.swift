import AppKit
import LoupeCore
import LoupeIndex
import SwiftUI

extension SidebarItem {
    /// The folder this item stands for: `""` for the top of the library, the path for an album or a group, nil otherwise.
    var albumFolder: String? {
        switch scope {
        case .unsorted: ""
        case .folder(let path), .folderTree(let path): path
        default: nil
        }
    }

    var isAlbum: Bool { if case .folder(let path)? = dropTarget { !path.isEmpty } else { false } }
}

/// Albums are folders: New Album, Rename, Delete Album and moving photos into an album. Prompts run as sheets on
/// the main window; the work runs in `Library` and errors are presented through the model.
extension AppModel {
    /// Asks for a name, and whether its originals are to be only in the cloud, and creates the album inside `parent`
    /// (`""` is the root). Returns its path.
    @discardableResult
    func newAlbum(in parent: String, select: Bool) async -> String? {
        let refusal = cloudAlbumRefusal(nil)
        let checkbox = NSButton(checkboxWithTitle: "Only in the cloud", target: nil, action: nil)
        checkbox.isEnabled = refusal == nil
        checkbox.toolTip = refusal ?? "This Mac keeps previews only: the originals are kept only in \(cloudName)."
        guard library != nil,
            let name = await Self.askName(
                title: "New Album", message: "The album is a new folder in \(Self.folderTitle(parent)).",
                button: "Create", initial: "", option: checkbox)
        else { return nil }
        return await createAlbum(named: name, in: parent, inCloud: checkbox.state == .on && refusal == nil, select: select)
    }

    /// `inCloud`: a cloud album, whose originals are kept only in the cloud.
    func createAlbum(named name: String, in parent: String, inCloud: Bool, select: Bool) async -> String? {
        guard let library else { return nil }
        do {
            let path = try await library.createFolder(named: name, inFolder: parent, inCloud: inCloud)
            if inCloud { refreshSidebar() }  // the mark, which the folder's watcher doesn't report
            if select { selectedItemID = "folder:" + path.precomposedStringWithCanonicalMapping }
            return path
        } catch {
            present(OrganizeError("Couldn't create the album “\(name)”: \(error.localizedDescription)"))
            return nil
        }
    }

    /// Renames an album or a group (its folder).
    func renameAlbum(_ item: SidebarItem) async {
        guard let library, let path = item.albumFolder, !path.isEmpty,
            let name = await Self.askName(
                title: "Rename “\(item.title)”", message: "This renames the folder in Finder.", button: "Rename",
                initial: Self.lastComponent(path))
        else { return }
        let wasSelected = selectedItemID == item.id
        do {
            let new = try await library.renameFolder(path, to: name)
            let newID = "folder:" + new.precomposedStringWithCanonicalMapping
            renameArrangement(from: "folder:" + path, to: newID)
            if wasSelected { selectedItemID = (item.id.hasPrefix(Self.pinnedPrefix) ? Self.pinnedPrefix : "") + newID }
        } catch {
            present(OrganizeError("Couldn't rename “\(item.title)”: \(error.localizedDescription)"))
        }
    }

    /// Asks, then moves the album's photos to the top of the library (in no album) and removes its folder if nothing else is in it.
    func deleteAlbum(_ item: SidebarItem) async {
        guard let library, item.isAlbum, let path = item.albumFolder, let window = NSApp.keyWindow else { return }
        let alert = NSAlert()
        alert.messageText = "Delete the album “\(item.title)”?"
        alert.informativeText = "Its photos stay in the library, in no album. Subfolders stay."
        alert.addButton(withTitle: "Delete Album")
        alert.addButton(withTitle: "Cancel")
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
        let names = await stems(ofPhotosIn: path)
        let errors = await library.deleteAlbum(path)
        PhotoGridController.presentErrors(errors, "Couldn't take out of the album", names: names, model: self)
    }

    /// Moves photos into an album folder, `""` being the top of the library (no album): see `moveNow`.
    func move(_ ids: [Int64], toFolder folder: String) {
        guard library != nil, !ids.isEmpty else { return }
        Task { await moveNow(ids, toFolder: folder) }
    }

    /// Opens the tag editor for the viewer's photo, or else the selection.
    func editTags() {
        let ids = viewerPhotoID.map { [$0] } ?? Array(selection)
        if !ids.isEmpty { tagEditorPhotoIDs = ids }
    }

    var canEditTags: Bool { library != nil && (viewerPhotoID != nil || !selection.isEmpty) }

    // MARK: - Helpers

    private func stems(ofPhotosIn folder: String) async -> [Int64: String] {
        guard let index = library?.index else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            let ids = (try? index.sections(for: PhotoQuery(scope: .folder(folder))).flatMap(\.photoIDs)) ?? []
            return Self.stems(ids, index: index)
        }.value
    }

    nonisolated static func stems(_ ids: [Int64], index: LibraryIndex) -> [Int64: String] {
        var names: [Int64: String] = [:]
        for id in ids { if let photo = try? index.photo(id: id) { names[id] = photo.stem } }
        return names
    }

    static func folderTitle(_ path: String) -> String {
        path.isEmpty ? "the library" : "“\(lastComponent(path).replacingOccurrences(of: ":", with: "/"))”"
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// A name prompt as a sheet on the main window; nil if cancelled or empty. `option`: a checkbox under the name.
    static func askName(title: String, message: String, button: String, initial: String, option: NSButton? = nil) async -> String? {
        guard let window = NSApp.keyWindow else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        if let option {
            let stack = NSStackView(views: [field, option])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.frame = NSRect(x: 0, y: 0, width: 260, height: 50)
            field.widthAnchor.constraint(equalToConstant: 260).isActive = true
            alert.accessoryView = stack
        } else {
            alert.accessoryView = field
        }
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

struct OrganizeError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The sidebar's context menu for one item: Pin / Unpin; Hide from Sidebar on the items Settings ▸ Sidebar lists; Change Icon… on albums, groups and smart albums; Icon ▸ on
/// connected folders; Nextcloud Link; Edit and
/// Delete Smart Album… on smart albums; New Album… (inside it on groups and albums) and New Smart Album… on
/// every item but devices; Rename… on albums and groups, Delete Album…, Keep Only in Cloud and Keep on This Mac on albums.
struct SidebarItemMenu: View {
    let item: SidebarItem
    let model: AppModel

    var body: some View {
        if model.isDevice(item) {
            Button("Eject “\(item.title)”") { model.eject(item) }.disabled(!model.canEject(item))
        }
        if model.canPin(item) {
            Button(model.isPinned(item) ? "Unpin" : "Pin") { model.togglePin(item) }
        }
        if model.canHideFromSidebar(item) {
            Button("Hide from Sidebar") { model.setShownInSidebar(AppModel.originalID(item.id), false) }
        }
        if model.canChangeIcon(item) {
            Button("Change Icon…") { model.iconPickerItemID = item.id }  // the row shows the picker
        }
        if case .connectedFolder(let id) = item.scope, let folder = model.connectedFolders.first(where: { $0.id == id })?.folder {
            ConnectedFolderIconMenu(folder: folder, model: model)
        }
        if let links = model.linkMenu(for: item) {
            Divider()
            ActionEntryView(entry: links, run: model.runAction)
        }
        if case .smartAlbum = item.scope {
            Divider()
            Button("Edit Smart Album…") { model.editSmartAlbum(item) }
        }
        if item.albumFolder == nil, !model.isDevice(item) {
            Divider()
            SidebarNewItems(model: model)
        }
        if case .smartAlbum = item.scope {
            Divider()
            Button("Delete Smart Album…") { Task { await model.deleteSmartAlbum(item) } }
        }
        if let folder = item.albumFolder {
            Divider()
            Button("New Album…") { Task { await model.newAlbum(in: folder, select: true) } }
            Button("New Smart Album…") { model.newSmartAlbum() }
            if !folder.isEmpty {
                Button("Rename…") { Task { await model.renameAlbum(item) } }
            }
            if item.isAlbum {
                Divider()
                Button("Delete Album…") { Task { await model.deleteAlbum(item) } }
                Divider()
                let refusal = item.isInCloud ? nil : model.cloudAlbumRefusal(folder)
                Toggle("Keep Only in Cloud", isOn: Binding(get: { item.isInCloud }, set: { isOn in
                    if isOn { Task { await model.keepAlbumOnlyInCloud(folder) } }
                }))
                .disabled(item.isInCloud || refusal != nil)
                .help(refusal ?? "")
                Button("Keep on This Mac") { Task { await model.keepAlbumOnThisMac(folder) } }
            }
        }
    }
}

/// Icon ▸ of a connected folder: Automatic (guessed from its name) or one of the icons, the current one checked.
struct ConnectedFolderIconMenu: View {
    let folder: ConnectedFolder
    let model: AppModel

    var body: some View {
        Menu("Icon") {
            Toggle("Automatic", isOn: Binding(get: { folder.icon == nil }, set: { _ in model.setConnectedFolderIcon(folder.id, nil) }))
            Divider()
            ForEach(ConnectedFolder.Icon.allCases, id: \.self) { icon in
                Toggle(isOn: Binding(get: { folder.symbol == icon.symbol }, set: { _ in model.setConnectedFolderIcon(folder.id, icon) })) {
                    Label(icon.title, systemImage: icon.symbol)
                }
            }
        }
    }
}

/// New Album… (at the top of Albums) and New Smart Album…: in the menu of sidebar items and of the empty sidebar.
struct SidebarNewItems: View {
    let model: AppModel

    var body: some View {
        Button("New Album…") { Task { await model.newAlbum(in: "", select: true) } }
            .disabled(model.library == nil)
        Button("New Smart Album…") { model.newSmartAlbum() }
            .disabled(!model.canMakeSmartAlbum)
    }
}

/// Photos dragged from the grid onto an album go there as Add to has them go (`AppModel.dropPhotos`). The ids are read
/// from the drag pasteboard, one per item; anything else (Finder files) is refused.
struct SidebarDropDelegate: DropDelegate {
    let folder: String
    let model: AppModel

    private func photoIDs() -> [Int64] {
        PhotoGridController.photoIDs(in: NSPasteboard(name: .drag).pasteboardItems ?? [])
    }

    func validateDrop(info: DropInfo) -> Bool { !photoIDs().isEmpty }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        model.dropPhotos(photoIDs(), onto: folder)
    }
}

extension View {
    /// The context menu and the drop target of a sidebar row (no menu on devices; no drop on Library, Favorites,
    /// Recently Added, tags or groups).
    @ViewBuilder func sidebarOrganizing(_ item: SidebarItem, model: AppModel) -> some View {
        let withMenu = Group {
            if model.canPin(item) || item.albumFolder != nil || model.isDevice(item) {
                self.contextMenu { SidebarItemMenu(item: item, model: model) }
            } else {
                self
            }
        }
        if case .folder(let folder)? = item.dropTarget {
            withMenu.onDrop(of: [.fileURL], delegate: SidebarDropDelegate(folder: folder, model: model))
        } else {
            withMenu
        }
    }
}
