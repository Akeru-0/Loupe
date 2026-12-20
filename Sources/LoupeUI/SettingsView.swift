import AppKit
import LoupeCore
import LoupeFeatures
import SwiftUI

enum SettingsTab { case general, `import`, faces, cloud, sidebar, editing, sharing, updates }

public struct SettingsView: View {
    var model: AppModel
    @Environment(\.openWindow) private var openWindow
    // `@State` is a macro in this SDK and its plugin ships only with Xcode, so the `State` values are spelled out.
    /// One entry per line; edits take effect on Apply, since they rescan the library.
    private let markers: State<String>
    private let exclusions: State<String>
    private let editor: State<URL?>
    private let removeLocation: State<Bool>
    private let deleteFromCard: State<Bool>

    public init(model: AppModel) {
        self.model = model
        markers = State(initialValue: model.settings.editMarkers.joined(separator: "\n"))
        exclusions = State(initialValue: model.settings.excludedFolderNames.joined(separator: "\n"))
        editor = State(initialValue: EditorPreferences.defaultEditor)
        removeLocation = State(initialValue: SharePreferences.removeLocation)
        deleteFromCard = State(initialValue: model.preferences.bool(forKey: ImportModel.deleteSourcesKey) ?? false)
    }

    public var body: some View {
        TabView(selection: Binding(get: { model.settingsTab }, set: { model.settingsTab = $0 })) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { page { librarySection } }
            Tab("Import", systemImage: "square.and.arrow.down", value: SettingsTab.import) {
                page {
                    ApplePhotosSection(model: model, importer: model.applePhotosImport)
                    cardsSection
                }
            }
            Tab("Faces", systemImage: "person.crop.square", value: SettingsTab.faces) { page { FacesSection(model: model, faceModel: model.faceModel) } }
            Tab("Cloud", systemImage: "icloud", value: SettingsTab.cloud) {
                page {
                    cloudSection
                    if model.uploadFolder != nil { CloudOriginalsSection(model: model) }
                    ConnectedFoldersSection(model: model)
                }
            }
            Tab("Sidebar", systemImage: "sidebar.left", value: SettingsTab.sidebar) { scrollingPage { SidebarSettingsSection(model: model) } }
            Tab("Editing", systemImage: "pencil", value: SettingsTab.editing) { page { editingSection } }
            Tab("Sharing", systemImage: "square.and.arrow.up", value: SettingsTab.sharing) { page { sharingSection } }
            Tab("Updates", systemImage: "arrow.down.circle", value: SettingsTab.updates) { page { UpdatesSection(model: model) } }
        }
        .frame(width: 560)
    }

    /// One settings tab: a grouped form, as tall as its content.
    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A tab too long for the screen: a usual height, and its form scrolls.
    private func scrollingPage(@ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .frame(height: 520)
    }

    // MARK: - Sections

    @ViewBuilder private var librarySection: some View {
        Section("Library") {
            LabeledContent("Root folder") {
                HStack {
                    Text(model.settings.rootPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.settings.rootPath)
                    Button("Choose…", action: chooseRoot)
                }
            }
            if let override = model.rootOverride {
                Text("This launch uses \(override) (-LoupeRoot).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Edit markers") { lines(markers.projectedValue) }
            LabeledContent("Excluded folders") { lines(exclusions.projectedValue) }
            HStack {
                Text("One per line. Applying rescans the library.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply", action: applyLibrary)
                    .disabled(edited == model.settings)
            }
        }
    }

    private var cardsSection: some View {
        Section("Camera Cards") {
            Toggle("Delete from card after import", isOn: deleteFromCard.projectedValue)
                .onChange(of: deleteFromCard.wrappedValue) { _, on in
                    model.preferences.set(on, forKey: ImportModel.deleteSourcesKey)
                }
            Text("Each photo is deleted from the card once its copy in the library is verified. Also in the import "
                + "window.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var editingSection: some View {
        Section("Editing") {
            LabeledContent("Default editor") {
                HStack {
                    Text(editor.wrappedValue.map { FileManager.default.displayName(atPath: $0.path) } ?? "None")
                    Button("Choose…") {
                        Task {
                            guard let app = await model.chooseApplication() else { return }
                            EditorPreferences.defaultEditor = app
                            editor.wrappedValue = app
                        }
                    }
                    if editor.wrappedValue != nil {
                        Button("Clear") {
                            EditorPreferences.defaultEditor = nil
                            editor.wrappedValue = nil
                        }
                    }
                }
            }
        }
    }

    private var cloudSection: some View {
        Section("Cloud Upload") {
            LabeledContent("Upload to") {
                HStack {
                    Text(model.uploadFolder?.path ?? "Off")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.uploadFolder?.path ?? "")
                    Button("Choose…", action: chooseUploadFolder)
                    if model.uploadFolder != nil { Button("Turn Off") { model.setUploadFolder(nil) } }
                }
            }
            if model.uploadFolder != nil {
                if let summary = model.uploadSummary, let retry = summary.retry {
                    HStack {
                        RetryNowButton(wait: retry, action: model.tryUploadNow)
                        Text(summary.text)
                            .monospacedDigit()
                        Spacer()
                        Button("Try Now") { model.tryUploadNow() }
                    }
                }
                HStack {
                    Text(model.uploadStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    if model.uploadRetryWait == nil {
                        Button("Upload Now") { model.tryUploadNow() }
                            .disabled(isUploading)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Show Cloud Activity…") { openWindow(id: CloudActivityView.windowID) }
            }
            Picker("Upload speed", selection: Binding(get: { model.uploadSpeed }, set: { model.setUploadSpeed($0) })) {
                ForEach(AppModel.uploadSpeeds, id: \.self) { Text($0 == 0 ? "No limit" : "\($0) MB/s").tag($0) }
            }
            Text("Loupe spaces out its copies to stay near this on average. A large video can briefly go faster.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Picker("Check the whole backup", selection: Binding(get: { model.fullCheckDays }, set: { model.setFullCheckDays($0) })) {
                    ForEach(AppModel.fullCheckChoices, id: \.self) {
                        Text($0 == 1 ? "Daily" : $0 == 7 ? "Weekly" : "Every \($0) days").tag($0)
                    }
                }
                Button("Check Now") { model.checkWholeBackupNow() }
                    .disabled(model.uploadFolder == nil)
            }
            Text("Other backups look only at new and changed photos, so the cloud isn't asked about every folder each "
                + "time. The whole check finds copies that were deleted or changed in the cloud, and uploads them again.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Pick a folder your sync app uploads: iCloud Drive, Nextcloud, Dropbox, Google Drive, OneDrive or a NAS "
                + "share. Every photo is copied there into its album's folder and checked byte for byte; photos that "
                + "fail show in Unable to Upload. Once the cloud confirms a copy, it is made online-only to save space; "
                + "your originals stay on this Mac unless you free up space below. This is a copy, not a sync: deleting a photo in Loupe doesn't delete "
                + "its upload, and changes in the cloud don't come back. While it uploads, a Mac that is plugged in "
                + "doesn't go to sleep by itself.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var sharingSection: some View {
        Section("Sharing") {
            Toggle("Remove location when sharing", isOn: removeLocation.projectedValue)
                .onChange(of: removeLocation.wrappedValue) { _, on in SharePreferences.removeLocation = on }
        }
        Section("Cloud Folders") {
            ForEach(model.cloudFolders) { cloudFolderRow($0) }
            Button("Add Folder…") { Task { await model.addCloudFolder() } }
            Text("Photos are copied here; the folder's own app uploads them. Removing a folder only removes it from "
                + "Loupe.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        NextcloudSection(model: model, nextcloud: model.nextcloud)
    }

    private func cloudFolderRow(_ folder: CloudFolder) -> some View {
        func setting<Value>(_ key: WritableKeyPath<CloudFolder, Value>) -> Binding<Value> {
            Binding {
                (model.cloudFolders.first { $0.id == folder.id } ?? folder)[keyPath: key]
            } set: { value in
                // On top of what is saved now, so an edit never puts back another control's older value.
                guard var current = model.cloudFolders.first(where: { $0.id == folder.id }) else { return }
                current[keyPath: key] = value
                model.updateCloudFolder(current)
            }
        }
        return VStack(alignment: .leading) {
            HStack {
                TextField("Name", text: setting(\.name))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                Button("Remove") { model.removeCloudFolder(folder) }
            }
            Picker("Size", selection: setting(\.size)) {
                Text("Original").tag(CloudFolder.Size.original)
                Text("High Quality").tag(CloudFolder.Size.hq)
                Text("Small").tag(CloudFolder.Size.small)
            }
            Toggle("Remove location", isOn: setting(\.removeLocation))
        }
        .help(folder.path)
    }

    private func lines(_ text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.body.monospaced())
            .frame(height: 64)
    }

    /// The settings with the edited markers and exclusions; spaces are kept (" (edited" starts with one).
    private var edited: LibrarySettings {
        var s = model.settings
        s.editMarkers = markers.wrappedValue.components(separatedBy: .newlines).filter { !$0.isEmpty }
        s.excludedFolderNames = exclusions.wrappedValue.components(separatedBy: .newlines).filter { !$0.isEmpty }
        return s
    }

    private func applyLibrary() {
        model.updateSettings(edited)
    }

    private var isUploading: Bool { if case .running = model.uploadStatus { true } else { false } }

    private func chooseUploadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let iCloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        panel.directoryURL = model.uploadFolder
            ?? (FileManager.default.fileExists(atPath: iCloud.path) ? iCloud : nil)
        panel.message = "Choose a folder your sync app uploads (iCloud Drive, Dropbox, a NAS share…)."
        panel.prompt = "Upload Here"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.setUploadFolder(url)
        }
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: model.settings.rootPath, isDirectory: true)
        panel.message = "Choose the folder Loupe shows."
        panel.prompt = "Choose"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try model.checkNotConnected(url) } catch { return model.present(error) }
            var s = model.settings
            s.rootPath = url.path
            model.updateSettings(s)
        }
    }
}
