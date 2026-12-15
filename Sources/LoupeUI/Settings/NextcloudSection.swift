import AppKit
import LoupeFeatures
import SwiftUI

/// Settings ▸ Sharing ▸ Nextcloud: the connection, and the links Loupe made.
struct NextcloudSection: View {
    let model: AppModel
    let nextcloud: Nextcloud
    // `@State` is a macro whose plugin ships only with Xcode; see SettingsView.
    private let address: State<String>
    private let stopping: State<Set<String>>
    private let failure: State<String?>

    init(model: AppModel, nextcloud: Nextcloud) {
        self.model = model
        self.nextcloud = nextcloud
        address = State(initialValue: "")
        stopping = State(initialValue: [])
        failure = State(initialValue: nil)
    }

    var body: some View {
        Section("Nextcloud") {
            if let account = nextcloud.account {
                LabeledContent("Connected to") {
                    HStack {
                        Text("\(account.server) as \(account.loginName)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Disconnect") {
                            address.wrappedValue = account.server
                            Task { await nextcloud.disconnect() }
                        }
                    }
                }
                .task { await nextcloud.refreshRules() }
                LabeledContent("Shared copies go to") {
                    HStack {
                        Text(nextcloud.sharesFolder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(nextcloud.sharesFolder)
                        Button("Choose…") {
                            chooseFolder("Choose a folder in your Nextcloud folder for the copies that links share.", model.setSharesFolder)
                        }
                    }
                }
                caption("A folder on your Nextcloud. Another choice is for new links only: copies already shared stay where "
                    + "they are, as moving them could break their links.")
                LabeledContent("Private links go to") {
                    HStack {
                        Text(nextcloud.privateFolder?.path ?? "Not set")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(nextcloud.privateFolder?.path ?? "")
                        Button("Choose…") {
                            chooseFolder("Choose a folder in your Nextcloud folder that others can open.", model.setPrivateFolder)
                        }
                        if nextcloud.privateFolder != nil {
                            Button("Clear") { change(nextcloud.clearPrivateFolder) }
                        }
                    }
                }
                if let folder = nextcloud.privateFolder {
                    Toggle("Remove location from photos in private links", isOn: Binding(
                        get: { folder.removeLocation },
                        set: { removes in change { try nextcloud.setRemovesPrivateLocation(removes) } }))
                }
                caption("Pick a folder that others can open in Nextcloud. Everyone with access to it can see all photos you put "
                    + "there, with or without the link.")
                ForEach(nextcloud.links) { row($0) }
                caption("Share ▸ Nextcloud Link makes links to photos, and right-clicking an album in the sidebar links to all of "
                    + "it. Stop Sharing ends a link and keeps its copies on your Nextcloud. A private link ends when you delete its copy. "
                    + "Links keep working after Disconnect."
                    + (nextcloud.links.allSatisfy(\.canDeleteCopy) ? "" : " Loupe can't delete the copies of links made with an "
                        + "earlier version; delete those in Nextcloud."))
            } else if nextcloud.isConnecting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Approve Loupe in your browser…")
                    Spacer()
                    Button("Cancel") { nextcloud.cancelConnecting() }
                }
            } else {
                HStack {
                    TextField("Address", text: address.projectedValue, prompt: Text("cloud.example.com"))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connect)
                    Button("Connect", action: connect)
                        .disabled(address.wrappedValue.allSatisfy(\.isWhitespace))
                }
                caption("Connect to share links to photos. You approve Loupe in your browser; it gets a key of its own, kept "
                    + "in your Keychain, and never sees your password.")
            }
            if let problem = failure.wrappedValue ?? nextcloud.problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private func row(_ link: NextcloudLink) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(link.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                caption((link.isPrivateLink ? "Private" : link.hasPassword ? "Password" : "Public")
                    + " · \(link.created.formatted(date: .abbreviated, time: .shortened))"
                    + (link.expires.map { " · until \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""))
            }
            Spacer()
            Button("Copy Link") { model.copyLink(link.url, notice: "Link copied.") }
            Group {
                if link.isPrivateLink {
                    Button("Delete Copy…") { stop(link, deletingCopy: true) }
                } else if link.canDeleteCopy {
                    Menu("Stop Sharing") {
                        Button("Stop Sharing") { stop(link) }
                        Button("Stop Sharing and Delete Copy…") { stop(link, deletingCopy: true) }
                    }
                    .fixedSize()
                } else {
                    Button("Stop Sharing") { stop(link) }
                }
            }
            .disabled(stopping.wrappedValue.contains(link.id))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func connect() {
        failure.wrappedValue = nil
        Task { await nextcloud.connect(to: address.wrappedValue) }
    }

    private func change(_ change: () throws -> Void) {
        do { try change() } catch { model.present(error) }
    }

    private func chooseFolder(_ message: String, _ use: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let clouds = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage", isDirectory: true)
        let own = (try? FileManager.default.contentsOfDirectory(atPath: clouds.path))?.sorted().first { $0.hasPrefix("Nextcloud-") }
        panel.directoryURL = own.map { clouds.appendingPathComponent($0, isDirectory: true) } ?? clouds
        panel.message = message
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK, let url = panel.url { use(url) }
        }
    }

    private func stop(_ link: NextcloudLink, deletingCopy: Bool = false) {
        failure.wrappedValue = nil
        stopping.wrappedValue.insert(link.id)
        Task {
            do {
                if deletingCopy {
                    try await nextcloud.stopSharingAndDeleteCopy(link, model)
                } else {
                    try await nextcloud.stopSharing(link)
                    model.log("Stopped sharing \(link.name)")
                }
            } catch {
                failure.wrappedValue = error.localizedDescription
            }
            stopping.wrappedValue.remove(link.id)
        }
    }
}
