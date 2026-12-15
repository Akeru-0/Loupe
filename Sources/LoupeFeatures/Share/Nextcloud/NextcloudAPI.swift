import Foundation

/// The messages are shown and logged, so they never contain a link, key or password.
enum NextcloudError: LocalizedError {
    case invalidAddress
    case insecure(String)
    case foreignAddress(String)
    case redirected(to: String)
    case notApproved
    case signedOut
    /// The server's own message.
    case refused(status: Int, message: String)
    case http(Int)
    case unexpectedAnswer
    case linksOff
    case passwordRequired
    case incomplete
    /// `folder`: where copies that were already uploaded stay.
    case notUploaded(String, reason: String, folder: String?)
    case notLinked(reason: String, folder: String)
    case cancelled(folder: String?)
    case busy
    case nothingToShare(String)
    case sharesFolderMissing(String)
    case notInNextcloud
    case inBackup(String)
    case notDeletable(String, isPrivate: Bool = false)
    /// `isPrivate`: whoever can open the folder still sees them.
    case copiesKept(String, folder: String, reason: String, isPrivate: Bool)
    case notEmptied(String, reason: String)
    case notListed(reason: String)
    case notSynced(String)
    case stillShared(String, reason: String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter your Nextcloud's address, such as cloud.example.com."
        case .insecure(let host):
            "Loupe connects only over https. If you did enter an https address, \(host) itself gives out http ones, which "
                + "its administrator can correct (overwriteprotocol)."
        case .foreignAddress(let host):
            "\(host) sent Loupe to a different server, so Loupe stopped. Enter the address Nextcloud uses itself."
        case .redirected(let address): "The server redirects to \(address). Connect to that address instead."
        case .notApproved: "Loupe wasn't approved in the browser within 20 minutes. Connect again to retry."
        case .signedOut: "Nextcloud no longer accepts Loupe's key. Connect Nextcloud again in Settings ▸ Sharing."
        case .refused(_, let message): "Nextcloud refused: \(message)"
        case .http(403): "Nextcloud doesn't allow this (HTTP 403)."
        case .http(413): "The file is too large for the server (HTTP 413)."
        case .http(507): "Your Nextcloud is full (HTTP 507)."
        case .http(let status): "The server answered with an error (HTTP \(status))."
        case .unexpectedAnswer: "The server's answer wasn't what Nextcloud sends. Is the address right?"
        case .linksOff: "Share links are turned off on your Nextcloud."
        case .passwordRequired: "Your Nextcloud requires a password for links. Use Link with Password."
        case .incomplete: "The upload is incomplete."
        case .notUploaded(let name, let reason, let folder):
            "No link was made: \(name) couldn't be shared.\n\(reason)"
                + (folder.map { "\nWhat was already uploaded stays in \($0) on your Nextcloud." } ?? "")
        case .notLinked(let reason, let folder):
            "No link was made.\n\(reason)\nThe uploaded copies stay in \(folder) on your Nextcloud."
        case .cancelled(let folder):
            "No link was made." + (folder.map { " What was already uploaded stays in \($0) on your Nextcloud." } ?? "")
        case .busy: "Another link is still being made. Wait until it's done, or cancel it."
        case .nothingToShare(let name): "There are no photos in \(name) to share."
        case .sharesFolderMissing(let folder):
            "Nothing was uploaded: the folder \(folder) isn't on your Nextcloud. If it's new, wait until the "
                + "Nextcloud app has synced it; if its disk is disconnected, connect it. You can choose another in Settings ▸ Sharing."
        case .notInNextcloud: "Choose a folder inside your Nextcloud folder, so that Loupe can find it on the server."
        case .inBackup(let folder): "\(folder) belongs to the cloud upload. Choose a folder outside it."
        case .notDeletable(let folder, let isPrivate):
            "Loupe doesn't delete anything at “\(folder)” on your Nextcloud: it is, holds, or is inside a folder Loupe uses for "
                + "something else. Nothing was changed. "
                + (isPrivate ? "If that is a cloud folder in Settings ▸ Sharing, remove it from the list there and try again."
                    : "You can still use Stop Sharing.")
        case .copiesKept(let name, let folder, let reason, true):
            "Copies of \(name) are still in \(folder), for everyone who can open it in Nextcloud. \(reason)"
        case .copiesKept(let name, let folder, let reason, false):
            "\(name) is no longer shared, but copies remain in \(folder) on your Nextcloud. \(reason)"
        case .notEmptied(let folder, let reason):
            "The copies were deleted, but the folder \(folder) stays on your Nextcloud. \(reason)"
        case .notListed(let reason):
            "The link was made and copied, but Settings can't list it after Loupe quits. Stop sharing or delete it in Nextcloud.\n\(reason)"
        case .notSynced(let name):
            "No link was made: \(name) didn't appear on your Nextcloud within 2 minutes. Is the Nextcloud app running and "
                + "finished syncing? Its copy stays in the folder, so you can try again later."
        case .stillShared(let name, let reason): "\(name) is still shared. \(reason)"
        case .notConnected: "Connect Nextcloud in Settings ▸ Sharing first."
        }
    }
}

public struct NextcloudAccount: Codable, Equatable, Sendable {
    /// `https://cloud.example.com` or `https://example.com/nextcloud`, with no slash at the end.
    public var server: String
    public var loginName: String
    /// The name in file paths; can differ from the login name.
    public var userID: String
    var appPassword: String
}

/// What the server allows for public links.
struct LinkRules: Codable, Equatable, Sendable {
    var publicLinks = true
    var passwordRequired = false
    /// Links must end within so many days.
    var maxDays: Int?
}

/// The requests Loupe makes to Nextcloud: OCS for shares, WebDAV for files.
struct NextcloudAPI: Sendable {
    let account: NextcloudAccount
    let transport: any HTTPTransport

    private static let sharesPath = "/ocs/v2.php/apps/files_sharing/api/v1/shares"

    // MARK: Account

    func userID() async throws -> String {
        guard let user = try await ocs("GET", "/ocs/v2.php/cloud/user") as? [String: Any],
            let id = user["id"] as? String, !id.isEmpty
        else { throw NextcloudError.unexpectedAnswer }
        return id
    }

    /// A key the server no longer knows counts as revoked.
    func revokeKey() async throws {
        do { _ = try await ocs("DELETE", "/ocs/v2.php/core/apppassword") } catch NextcloudError.signedOut {}
    }

    func rules() async throws -> LinkRules {
        guard let data = try await ocs("GET", "/ocs/v2.php/cloud/capabilities") as? [String: Any],
            let capabilities = data["capabilities"] as? [String: Any]
        else { throw NextcloudError.unexpectedAnswer }
        let sharing = capabilities["files_sharing"] as? [String: Any]
        let links = sharing?["public"] as? [String: Any]
        let password = links?["password"] as? [String: Any], expiry = links?["expire_date"] as? [String: Any]
        return LinkRules(
            publicLinks: sharing?["api_enabled"] as? Bool != false && links?["enabled"] as? Bool == true,
            passwordRequired: password?["enforced"] as? Bool == true,
            maxDays: expiry?["enforced"] as? Bool == true ? expiry?["days"].flatMap { Int("\($0)") } : nil)
    }

    // MARK: Shares

    struct Share: Equatable {
        var id: String
        var url: String
        var expires: Date?
    }

    /// A read-only link to a file or folder, whoever has it (and the password, if given).
    func createShare(path: String, password: String?, endDate: Date?) async throws -> Share {
        var form = [("path", "/" + path), ("shareType", "3"), ("permissions", "1")]
        if let password { form.append(("password", password)) }
        if let endDate { form.append(("expireDate", endDate.formatted(Self.day))) }
        guard let share = try await ocs("POST", Self.sharesPath, form: form) as? [String: Any],
            let id = share["id"], let url = share["url"] as? String, !url.isEmpty
        else { throw NextcloudError.unexpectedAnswer }
        let expires = (share["expiration"] as? String).flatMap { try? Self.day.parse(String($0.prefix(10))) }
        return Share(id: "\(id)", url: url, expires: expires)
    }

    /// Returns once the share is gone, also if it already was. Nextcloud answers "not found" for a locked file too, so
    /// that is checked.
    func deleteShare(_ id: String) async throws {
        let path = Self.sharesPath + "/" + Self.encoded(id)
        do {
            _ = try await ocs("DELETE", path)
        } catch let refusal as NextcloudError {
            guard case .refused(404, _) = refusal else { throw refusal }
            do { _ = try await ocs("GET", path) } catch NextcloudError.refused(404, _) { return }
            throw refusal
        }
    }

    // MARK: Files (paths are below the user's files, without a slash at the start)

    /// False if something with that name is already there.
    func makeFolder(_ path: String) async throws -> Bool {
        let status = try await dav("MKCOL", path).status
        if status == 405 { return false }
        guard status == 201 else { throw NextcloudError.http(status) }
        return true
    }

    /// What is at a path on the server.
    struct Item: Equatable {
        var name: String
        var id: String
        var size: Int64
        var isFolder: Bool
    }

    /// Uploads under the file's name with `number`, or the next one that is free, and returns the number used. Tries
    /// twice more if the connection or the server has trouble. `isOurs`: the folder was made for this upload, so a file
    /// of the right size there after a lost answer is this one.
    func upload(_ file: URL, to folder: String, from first: Int, isOurs: Bool, time: NextcloudTime) async throws -> (item: Item, number: Int) {
        guard let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 else {
            throw NextcloudError.incomplete
        }
        var number = first, failures = 0, wasSent = false
        while number < first + 100 {
            let path = folder + "/" + CloudFolderSender.numbered(file, number)
            do {
                if wasSent, isOurs, let there = try await info(path), there.size == size { return (there, number) }
                wasSent = true
                let status = try await dav("PUT", path, headers: ["If-None-Match": "*"], file: file).status
                if status == 412 {
                    (number, wasSent) = (number + 1, false)
                    continue
                }
                guard (200..<300).contains(status) else { throw NextcloudError.http(status) }
                guard let there = try await info(path), there.size == size else { throw NextcloudError.incomplete }
                return (there, number)
            } catch where failures < 2 && Self.isTemporary(error) {
                failures += 1
                try await time.sleep(.seconds(5 * failures))
            }
        }
        throw NextcloudError.http(412)
    }

    private static func isTemporary(_ error: any Error) -> Bool {
        if let error = error as? URLError { return error.code != .cancelled }
        guard case .http(let status)? = error as? NextcloudError else { return false }
        return status == 423 || (500..<600).contains(status) && status != 507
    }

    /// Nil while nothing is there.
    func info(_ path: String) async throws -> Item? { try await properties(path, depth: 0)?.first?.item }

    /// What is directly in a folder; nil if it isn't there. Throws if the answer isn't clearly about this folder.
    func list(_ folder: String) async throws -> [Item]? {
        guard let entries = try await properties(folder, depth: 1) else { return nil }
        func parts(_ path: String) -> [String] {
            path.split(separator: "/").map { String($0).precomposedStringWithCanonicalMapping }
        }
        let own = try parts(Self.request("GET", address(of: folder)).url?.path(percentEncoded: false) ?? "")
        var items: [Item] = [], foundSelf = false
        for entry in entries {
            let path = parts(entry.href)
            if path == own { foundSelf = true } else if path.dropLast() == own[...] { items.append(entry.item) } else {
                throw NextcloudError.unexpectedAnswer
            }
        }
        guard foundSelf else { throw NextcloudError.unexpectedAnswer }
        return items
    }

    /// Deletes a file, or a folder with everything in it: `Nextcloud.deleteCopy` checks before. Already gone is fine.
    func delete(_ path: String) async throws {
        guard Self.isPlainPath(path), path.contains("/") else { throw NextcloudError.notDeletable(path) }
        let status = try await dav("DELETE", path).status
        guard (200..<300).contains(status) && status != 207 || status == 404 else { throw NextcloudError.http(status) }
    }

    /// Names separated by single slashes: nothing empty, and nothing that leads elsewhere.
    static func isPlainPath(_ path: String) -> Bool {
        path.components(separatedBy: "/").allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// Whether the user shares what is at `path` with anyone, or (for a folder) a file directly in it.
    func isShared(_ path: String, isFolder: Bool) async throws -> Bool {
        for part in isFolder ? ["reshares", "subfiles"] : ["reshares"] {
            let query = "?path=" + Self.percentEncoded("/" + path) + "&\(part)=true"
            guard let shares = try await ocs("GET", Self.sharesPath + query) as? [Any] else { throw NextcloudError.unexpectedAnswer }
            if !shares.isEmpty { return true }
        }
        return false
    }

    private func properties(_ path: String, depth: Int) async throws -> [(href: String, item: Item)]? {
        let body = #"<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop>"#
            + "<oc:fileid/><oc:size/><d:resourcetype/></d:prop></d:propfind>"
        let (status, data) = try await dav(
            "PROPFIND", path, headers: ["Depth": "\(depth)", "Content-Type": "application/xml"], body: Data(body.utf8))
        if status == 404 { return nil }
        guard status == 207 else { throw NextcloudError.http(status) }
        let properties = FileProperties()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = properties
        guard parser.parse(), !properties.entries.isEmpty else { throw NextcloudError.unexpectedAnswer }
        return try properties.entries.map { entry in
            guard let id = entry.values["fileid"], Int64(id) != nil, let size = entry.values["size"].flatMap({ Int64($0) }),
                let href = entry.values["href"].flatMap({ URL(string: $0)?.path(percentEncoded: false) })
            else { throw NextcloudError.unexpectedAnswer }
            return (href, Item(name: (href as NSString).lastPathComponent, id: id, size: size, isFolder: entry.isFolder))
        }
    }

    private final class FileProperties: NSObject, XMLParserDelegate {
        var entries: [(values: [String: String], isFolder: Bool)] = []
        private var text = ""
        func parser(_: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName _: String?, attributes _: [String: String]) {
            text = ""
            if namespaceURI == "DAV:", name == "response" { entries.append(([:], false)) }
            if namespaceURI == "DAV:", name == "collection", !entries.isEmpty { entries[entries.count - 1].isFolder = true }
        }
        func parser(_: XMLParser, foundCharacters string: String) { text += string }
        func parser(_: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName _: String?) {
            guard !entries.isEmpty, namespaceURI == "http://owncloud.org/ns" || name == "href" else { return }
            entries[entries.count - 1].values[name] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: Requests

    private func address(of path: String) -> String {
        account.server + "/remote.php/dav/files/" + Self.encoded(account.userID) + "/"
            + path.split(separator: "/").map { Self.encoded(String($0)) }.joined(separator: "/")
    }

    private func dav(
        _ method: String, _ path: String, headers: [String: String] = [:], body: Data? = nil, file: URL? = nil
    ) async throws -> (status: Int, data: Data) {
        var request = try Self.request(method, address(of: path))
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        return try await authorized(request, file: file)
    }

    /// The answer's `data`. OCS puts a status of its own inside the answer, which can be an error in an HTTP 200.
    private func ocs(_ method: String, _ path: String, form: [(String, String)] = []) async throws -> Any? {
        var request = try Self.request(method, account.server + path)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        if !form.isEmpty { Self.setForm(form, on: &request) }
        let (status, data) = try await authorized(request)
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ocs = answer["ocs"] as? [String: Any], let meta = ocs["meta"] as? [String: Any],
            let code = meta["statuscode"] as? Int
        else {
            throw (200..<300).contains(status) ? NextcloudError.unexpectedAnswer : .http(status)
        }
        if code == 997 { throw NextcloudError.signedOut }
        guard (200..<300).contains(status), code == 100 || code == 200 else {
            let message = meta["message"] as? String ?? ""
            let failed = (200..<300).contains(status) ? code : status
            throw message.isEmpty ? NextcloudError.http(failed) : .refused(status: failed, message: message)
        }
        return ocs["data"]
    }

    private func authorized(_ request: URLRequest, file: URL? = nil) async throws -> (status: Int, data: Data) {
        var request = request
        let key = Data("\(account.loginName):\(account.appPassword)".utf8).base64EncodedString()
        request.setValue("Basic " + key, forHTTPHeaderField: "Authorization")
        let (status, data) = try await Self.send(request, file: file, over: transport)
        if status == 401 { throw NextcloudError.signedOut }
        return (status, data)
    }

    static func request(_ method: String, _ address: String) throws -> URLRequest {
        guard let url = URL(string: address) else { throw NextcloudError.invalidAddress }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = method == "PUT" ? 300 : 60  // without progress
        request.setValue("Loupe", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func setForm(_ form: [(String, String)], on request: inout URLRequest) {
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // Not through `encoded`: a password must arrive exactly as typed.
        request.httpBody = Data(form.map { $0 + "=" + percentEncoded($1) }.joined(separator: "&").utf8)
    }

    /// Redirects come back as answers (`URLSessionTransport`); here they become an error naming the other address.
    static func send(_ request: URLRequest, file: URL? = nil, over transport: any HTTPTransport) async throws -> (status: Int, data: Data) {
        let (data, response) = try await transport.send(request, file: file)
        if (300..<400).contains(response.statusCode) {
            let target = response.value(forHTTPHeaderField: "Location")
                .flatMap { URL(string: $0, relativeTo: request.url) }
                .flatMap { try? NextcloudLogin.server(fromTyped: $0.absoluteString) }
            guard let target else { throw NextcloudError.http(response.statusCode) }
            throw NextcloudError.redirected(to: target)
        }
        return (response.statusCode, data)
    }

    /// One part of a path, so `#`, `?`, `%` and `/` in it are data. Nextcloud keeps names composed, macOS may not.
    static func encoded(_ part: String) -> String { percentEncoded(part.precomposedStringWithCanonicalMapping) }

    private static func percentEncoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }

    /// `2027-03-09`, the day as it is here.
    private static var day: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    }
}
