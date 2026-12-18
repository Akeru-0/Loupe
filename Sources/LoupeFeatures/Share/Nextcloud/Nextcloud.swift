import AppKit
import Foundation
import LoupeCore
import LoupeIndex
import Observation

/// A link Loupe made, for Settings. The address lets anyone in, so it is kept like the account's key.
public struct NextcloudLink: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var url: String
    public var hasPassword: Bool
    public var created: Date
    public var expires: Date?
    /// The account it belongs to: server and user.
    var owner: String
    /// Nil for links made before Loupe recorded this.
    var copy: Copy?
    /// Not a share: an address for those who can open the copy anyway. Missing in what earlier versions saved.
    var isPrivate: Bool?

    /// What Loupe uploaded for the link, so that it can delete exactly that.
    struct Copy: Codable, Equatable, Sendable {
        struct File: Codable, Equatable, Sendable {
            /// In the copy's folder; the copy itself if it is a single file.
            var name: String
            var id: String
            var size: Int64
        }
        var path: String
        var id: String
        var isFolder: Bool
        var files: [File]

        /// Where the files are.
        var folder: String { isFolder ? path : (path as NSString).deletingLastPathComponent }
    }

    public var canDeleteCopy: Bool { copy != nil }
    public var isPrivateLink: Bool { isPrivate == true }
}

/// Where private links' copies go: a folder that others can open in Nextcloud.
public struct PrivateFolder: Codable, Equatable, Sendable {
    /// On the server.
    public var path: String
    public var removeLocation = true
}

/// What a link being made is doing, for the notice in the window.
public struct LinkProgress: Equatable, Sendable {
    public var text: String
    public var canCancel = true
}

/// The connected Nextcloud and the links made there. Everything kept is in the `SecretStore`.
@MainActor @Observable public final class Nextcloud {
    public private(set) var account: NextcloudAccount?
    /// What went wrong connecting or disconnecting, for Settings.
    public private(set) var problem: String?
    /// As the server last said; nil before it was asked.
    private(set) var rules: LinkRules?
    private var allLinks: [NextcloudLink] = []
    private var connecting: Task<Void, any Error>?
    /// The folder for shared copies chosen per account (`owner`), as a path on the server.
    private var sharesFolders: [String: String] = [:]
    private var privateFolders: [String: PrivateFolder] = [:]
    public internal(set) var progress: LinkProgress?
    @ObservationIgnored private var linkTask: Task<Void, any Error>?
    /// How long removing a cancelled upload may take.
    @ObservationIgnored var cleanupLimit: Duration = .seconds(30)
    /// Folders on this Mac that the cloud upload and Share's cloud folders use. Set by the app.
    @ObservationIgnored public var foldersInUse: @MainActor () -> (backups: [URL], cloudFolders: [URL]) = { ([], []) }
    /// Connected cloud folders on this Mac, in which nothing may be changed. Set by the app.
    @ObservationIgnored public var connectedFolders: @MainActor () -> [URL] = { [] }
    /// Where those of the files are that aren't on this Mac. Set by the app.
    @ObservationIgnored public var cloudSources: @MainActor (_ files: [URL]) async throws -> [URL: CloudSource] = { _ in [:] }
    /// Downloads a file's original unless it is on this Mac. Called before each one is read. Set by the app.
    @ObservationIgnored public var fetchOriginal: @MainActor (_ file: URL) async throws -> Void = { _ in }

    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored let transport: any HTTPTransport
    @ObservationIgnored let time: NextcloudTime
    @ObservationIgnored private let open: @MainActor (URL) -> Void

    private struct Saved: Codable {
        var account: NextcloudAccount?
        var rules: LinkRules?
        var links: [NextcloudLink] = []
        /// Missing in what earlier versions saved.
        var sharesFolders: [String: String]?
        var privateFolders: [String: PrivateFolder]?
    }

    public init(
        secrets: any SecretStore = MemorySecrets(), transport: any HTTPTransport = URLSessionTransport(),
        time: NextcloudTime = .real, open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.secrets = secrets
        self.transport = transport
        self.time = time
        self.open = open
    }

    public var isConnecting: Bool { connecting != nil }
    /// The connected account's, newest first.
    public var links: [NextcloudLink] {
        guard let account else { return [] }
        return allLinks.filter { $0.owner == Self.owner(account) }.reversed()
    }
    var api: NextcloudAPI? { account.map { NextcloudAPI(account: $0, transport: transport) } }

    /// Reads what was kept, off the main thread: macOS may ask the user for permission first.
    public func load() async {
        let secrets = secrets
        let read = await Task.detached { Result { try secrets.read() } }.value
        do {
            guard account == nil, let data = try read.get() else { return }
            let saved = try JSONDecoder().decode(Saved.self, from: data)
            (account, rules, allLinks, sharesFolders) = (saved.account, saved.rules, saved.links, saved.sharesFolders ?? [:])
            privateFolders = saved.privateFolders ?? [:]
        } catch { problem = error.localizedDescription }
    }

    // MARK: Connecting

    /// Returns once connected, cancelled or failed (`problem`).
    public func connect(to address: String) async {
        guard connecting == nil, account == nil else { return }
        problem = nil
        let task = Task { try await signIn(to: address) }
        connecting = task
        defer { connecting = nil }
        do { try await task.value } catch { if !task.isCancelled { problem = error.localizedDescription } }
    }

    public func cancelConnecting() { connecting?.cancel() }

    private func signIn(to address: String) async throws {
        let login = NextcloudLogin(server: try NextcloudLogin.server(fromTyped: address), transport: transport, time: time)
        var account = try await login.run(open: open)
        do {
            account.userID = try await NextcloudAPI(account: account, transport: transport).userID()
            try Task.checkCancellation()
            try use(account)
        } catch {
            await NextcloudLogin.revoke(account, over: transport)
            throw error
        }
        await refreshRules()
    }

    func use(_ account: NextcloudAccount) throws {
        try save(account: account, rules: nil, links: allLinks)
    }

    /// Forgets the key here whatever the server says. The links stay kept, for when the same account is back.
    public func disconnect() async {
        guard let api else { return }
        problem = nil
        do {
            try save(account: nil, rules: nil, links: allLinks)
        } catch {
            problem = "Loupe's key couldn't be removed from the Keychain. \(error.localizedDescription)"
            (account, rules) = (nil, nil)
        }
        do { try await api.revokeKey() } catch {
            problem = [problem, "Loupe forgot its key, but it couldn't be revoked: \(error.localizedDescription) Remove "
                + "“Loupe” in Nextcloud under Settings ▸ Security."].compactMap(\.self).joined(separator: "\n")
        }
    }

    // MARK: The folders for copies

    static let defaultSharesFolder = "Loupe Shares"
    var chosenSharesFolder: String? { account.flatMap { sharesFolders[Self.owner($0)] } }
    /// Where public and password links' copies go, as a path on the server.
    public var sharesFolder: String { chosenSharesFolder ?? Self.defaultSharesFolder }

    /// `url` is a folder in the Nextcloud app's folder on this Mac, outside the cloud upload's.
    public func setSharesFolder(_ url: URL) throws {
        let path = try folderPath(url)
        try changeFolders { sharesFolders[$0] = path }
    }

    /// Nil until one is chosen: no other folder will do, as others have to be able to open it.
    public var privateFolder: PrivateFolder? { account.flatMap { privateFolders[Self.owner($0)] } }

    /// The same folders as for `setSharesFolder`.
    public func setPrivateFolder(_ url: URL) throws {
        let path = try folderPath(url)
        try changeFolders { privateFolders[$0, default: PrivateFolder(path: path)].path = path }
    }

    public func clearPrivateFolder() throws { try changeFolders { privateFolders[$0] = nil } }

    public func setRemovesPrivateLocation(_ removes: Bool) throws {
        try changeFolders { privateFolders[$0]?.removeLocation = removes }
    }

    private func folderPath(_ url: URL) throws -> String {
        guard let path = Self.serverPath(of: url.resolvingSymlinksInPath().path), NextcloudAPI.isPlainPath(path)
        else { throw NextcloudError.notInNextcloud }
        if serverPaths(foldersInUse().backups).contains(where: { Self.isInside(path, $0) }) { throw NextcloudError.inBackup(path) }
        try checkNotConnected(path)
        return path.precomposedStringWithCanonicalMapping
    }

    func checkNotConnected(_ path: String) throws {
        if serverPaths(connectedFolders()).contains(where: { Self.isInside(path, $0) || Self.isInside($0, path) }) {
            throw NextcloudError.inConnectedFolder(path)
        }
    }

    /// Whether copies for links may go into this folder, or one around it.
    public func putsCopies(in folder: URL) -> Bool {
        guard account != nil else { return false }
        return serverPaths([folder]).contains { path in
            ([sharesFolder] + [privateFolder?.path].compactMap(\.self)).contains { Self.isInside($0, path) || Self.isInside(path, $0) }
        }
    }

    /// Changes the connected account's (`owner`) folders, unless that can't be kept.
    private func changeFolders(_ change: (String) -> Void) throws {
        guard let account else { throw NextcloudError.notConnected }
        let before = (sharesFolders, privateFolders)
        change(Self.owner(account))
        do { try save(account: account, rules: rules, links: allLinks) } catch {
            (sharesFolders, privateFolders) = before
            throw error
        }
    }

    // MARK: One link at a time

    /// Runs `work` unless another link is being made. It keeps the Mac awake, and `cancelLink` ends it.
    func makeLink(_ context: any ActionContext, _ work: @escaping @MainActor () async throws -> Void) async throws {
        guard linkTask == nil else { throw NextcloudError.busy }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Making a Nextcloud link")
        let task = Task { try await work() }
        linkTask = task
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            (linkTask, progress) = (nil, nil)
        }
        do { try await task.value } catch {
            guard task.isCancelled else { throw error }
            let outcome = if case .cancelled? = error as? NextcloudError { error.localizedDescription } else { "No link was made." }
            say("Cancelled. " + outcome, context)
        }
    }

    func say(_ message: String, _ context: any ActionContext) {
        context.log(message)
        context.notifyBriefly(message)
    }

    public func cancelLink() { if progress?.canCancel == true { linkTask?.cancel() } }

    // MARK: Rules and links

    /// Asks the server what it allows now; the old answer stays if that fails.
    public func refreshRules() async { _ = try? await currentRules() }

    @discardableResult func currentRules() async throws -> LinkRules {
        guard let api else { throw NextcloudError.notConnected }
        let new = try await api.rules()
        if account == api.account, new != rules { try? save(account: account, rules: new, links: allLinks) }
        return new
    }

    /// Loupe's links of the connected account, other than `link`, whose copies are, hold or are in `path`.
    func usesCopy(at path: String, besides link: NextcloudLink?) -> Bool {
        links.contains { other in
            other.id != link?.id && other.copy.map { Self.isInside($0.path, path) || Self.isInside(path, $0.path) } == true
        }
    }

    func add(_ link: NextcloudLink) throws {
        allLinks.append(link)  // listed until Loupe quits even if it can't be kept
        try save(account: account, rules: rules, links: allLinks)
    }

    /// Deletes the share on the server. The link stays listed if that fails.
    public func stopSharing(_ link: NextcloudLink) async throws {
        guard let api, Self.owner(api.account) == link.owner else { throw NextcloudError.notConnected }
        guard !link.isPrivateLink else { throw NextcloudError.notDeletable(link.name, isPrivate: true) }  // there is no share
        do { try await api.deleteShare(link.id) } catch {
            throw NextcloudError.stillShared(link.name, reason: error.localizedDescription)
        }
        try forget(link)
    }

    /// Takes the link off the list.
    func forget(_ link: NextcloudLink) throws {
        allLinks.removeAll { $0.id == link.id && $0.owner == link.owner }
        try save(account: account, rules: rules, links: allLinks)
    }

    static func owner(_ account: NextcloudAccount) -> String { account.server + " " + account.userID }

    private func save(account: NextcloudAccount?, rules: LinkRules?, links: [NextcloudLink]) throws {
        let saved = Saved(account: account, rules: rules, links: links, sharesFolders: sharesFolders, privateFolders: privateFolders)
        let isEmpty = account == nil && links.isEmpty && sharesFolders.isEmpty && privateFolders.isEmpty
        try secrets.write(isEmpty ? nil : JSONEncoder().encode(saved))
        (self.account, self.rules, allLinks) = (account, rules, links)
    }
}
