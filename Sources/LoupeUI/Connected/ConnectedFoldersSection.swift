import LoupeIndex
import SwiftUI

/// Settings ▸ Cloud ▸ Connected Folders.
struct ConnectedFoldersSection: View {
    var model: AppModel

    var body: some View {
        Section("Connected Folders") {
            ForEach(model.connectedFolders) { ConnectedFolderRow(model: model, status: $0) }
            Button("Connect Folder…") { Task { await model.connectFolder() } }.disabled(model.library == nil)
            Text("Shows the photos your phone uploads to a cloud folder without storing them on this Mac. Opening one "
                + "downloads a copy for a while (at most 5 GB in all). Loupe changes nothing in the folder: ratings, "
                + "tags and favorites are kept in the library. Removing a folder only disconnects it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ConnectedFolderRow: View {
    let model: AppModel
    let status: AppModel.ConnectedFolderStatus
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let name: State<String>

    init(model: AppModel, status: AppModel.ConnectedFolderStatus) {
        self.model = model
        self.status = status
        name = State(initialValue: status.folder.name)
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("Name", text: name.projectedValue)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(rename)
                Button("Remove") { Task { await model.disconnectFolder(status.id) } }
            }
            Picker("Icon", selection: Binding(
                get: { status.folder.icon }, set: { model.setConnectedFolderIcon(status.id, $0) }
            )) {
                Text("Automatic (\(ConnectedFolder.Icon.guess(fromName: status.folder.name).title))").tag(ConnectedFolder.Icon?.none)
                Divider()
                ForEach(ConnectedFolder.Icon.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
            }
            Toggle("Show in Library", isOn: Binding(
                get: { status.folder.showsInLibrary }, set: { model.setConnectedFolder(status.id, showsInLibrary: $0) }))
            if let note = status.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .help(status.folder.path)
        .task(id: name.wrappedValue) {  // once typing pauses
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { rename() }
        }
        .onDisappear(perform: rename)
    }

    private func rename() {
        if name.wrappedValue != status.folder.name { model.setConnectedFolder(status.id, name: name.wrappedValue) }
    }
}

extension AppModel.ConnectedFolderStatus {
    var note: String? {
        var notes: [String] = []
        switch state {
        case .notListedYet: notes.append("Looking for photos…")
        case .available: break
        case .unavailable: notes.append("Not available right now. The photos known so far are shown.")
        case .doubted:
            notes.append("Most of the photos seem to be gone. Loupe still shows them, in case the cloud is only signed out, and "
                + "looks again for a day.")
        }
        if !folder.costlyKinds.isEmpty {
            notes.append("No previews for \(folder.costlyKinds.map { $0.uppercased() }.joined(separator: ", ")) files: the cloud "
                + "would download the originals for them.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }
}
