import Foundation
import LoupeCore
@testable import LoupeFeatures

/// A Nextcloud in memory: sign-in, files, capabilities and shares, as Loupe uses them. Nothing goes over the network.
final class FakeNextcloud: HTTPTransport, @unchecked Sendable {
    struct Call {
        var method: String, url: String, headers: [String: String], body: String
        /// True if the body was handed over as a file to stream.
        var fromFile: Bool { file != nil }
        var file: URL?
    }
    typealias Reply = (status: Int, headers: [String: String], body: String)

    static let account = NextcloudAccount(
        server: "https://cloud.example.com", loginName: "login@example.com", userID: "user 1", appPassword: "app-key-secret")
    static let shareURL = "https://cloud.example.com/s/LINKTOKEN"
    static let root = "https://cloud.example.com/remote.php/dav/files/user%201"

    private let lock = NSLock()
    private var _calls: [Call] = []
    /// Encoded path below the user's files → contents.
    private var _files: [String: Data] = [:]
    private var _folders: Set<String> = []
    private var _shares: Set<String> = []
    private var _ids: [String: String] = [:]
    private var _sharedElsewhere: Set<String> = []
    private var _modified: [String: Date] = [:]
    private var _nextID = 100
    private var _hangs: (@Sendable (Call) -> Bool)?
    private var _answer: (@Sendable (Call) throws -> Reply?)?
    private var _publicLinks = #"{"enabled":true,"password":{"enforced":false},"expire_date":{"enabled":false}}"#

    var calls: [Call] { lock.withLock { _calls } }
    var files: [String: Data] { get { lock.withLock { _files } } set { lock.withLock { _files = newValue } } }
    var folders: Set<String> { get { lock.withLock { _folders } } set { lock.withLock { _folders = newValue } } }
    var shares: Set<String> { get { lock.withLock { _shares } } set { lock.withLock { _shares = newValue } } }
    /// File ids by encoded path; "42" for what wasn't uploaded here.
    var ids: [String: String] { get { lock.withLock { _ids } } set { lock.withLock { _ids = newValue } } }
    /// By encoded path; the same old day for all others.
    var modified: [String: Date] { get { lock.withLock { _modified } } set { lock.withLock { _modified = newValue } } }
    static let day = Date(timeIntervalSince1970: 1_700_000_000)
    /// Encoded paths with a share Loupe doesn't know of.
    var sharedElsewhere: Set<String> {
        get { lock.withLock { _sharedElsewhere } } set { lock.withLock { _sharedElsewhere = newValue } }
    }
    /// Requests that only end by being cancelled.
    var hangs: (@Sendable (Call) -> Bool)? { get { lock.withLock { _hangs } } set { lock.withLock { _hangs = newValue } } }
    /// Answers instead of the fake server, unless it returns nil.
    var answer: (@Sendable (Call) throws -> Reply?)? {
        get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } }
    }
    /// `capabilities.files_sharing.public`
    var publicLinks: String { get { lock.withLock { _publicLinks } } set { lock.withLock { _publicLinks = newValue } } }

    func calls(_ method: String, _ part: String = "") -> [Call] { calls.filter { $0.method == method && (part.isEmpty || $0.url.contains(part)) } }

    static func ocs(_ data: String, code: Int = 200, message: String = "OK", http: Int = 200) -> Reply {
        (http, [:], #"{"ocs":{"meta":{"status":"x","statuscode":\#(code),"message":"\#(message)"},"data":\#(data)}}"#)
    }

    func send(_ request: URLRequest, file: URL?) async throws -> (Data, HTTPURLResponse) {
        let data = try file.map { try Data(contentsOf: $0) } ?? request.httpBody ?? Data()
        let call = Call(
            method: request.httpMethod ?? "GET", url: request.url!.absoluteString, headers: request.allHTTPHeaderFields ?? [:],
            body: file == nil ? String(decoding: data, as: UTF8.self) : "", file: file)
        lock.withLock { _calls.append(call) }
        if hangs?(call) == true { try await Task.sleep(for: .seconds(600)) }
        let reply = try answer?(call) ?? lock.withLock { respond(call, data) }
        if Task.isCancelled { throw URLError(.cancelled) }  // the server did it, but nobody hears the answer
        return (Data(reply.body.utf8),
                HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!)
    }

    private func respond(_ call: Call, _ data: Data) -> Reply {
        if call.url.hasSuffix("/cloud/capabilities") {
            return Self.ocs(#"{"capabilities":{"files_sharing":{"api_enabled":true,"public":\#(_publicLinks)}}}"#)
        }
        if call.url.hasSuffix("/cloud/user") { return Self.ocs(#"{"id":"user 1"}"#) }
        if call.url.hasSuffix("/core/apppassword") { return Self.ocs("[]") }
        if let range = call.url.range(of: "/api/v1/shares?path=") {
            let query = call.url[range.upperBound...].components(separatedBy: "&")
            let path = String(query[0].removingPercentEncoding!.dropFirst()).split(separator: "/")
                .map { NextcloudAPI.encoded(String($0)) }.joined(separator: "/")
            guard _files[path] != nil || _folders.contains(path) else {
                return Self.ocs("[]", code: 404, message: "Wrong path", http: 404)
            }
            let shared = query.contains("subfiles=true")
                ? _sharedElsewhere.contains { $0.hasPrefix(path + "/") } : _sharedElsewhere.contains(path)
            return Self.ocs(shared ? #"[{"id":"99"}]"# : "[]")
        }
        if let range = call.url.range(of: "/api/v1/shares") {
            let id = call.url[range.upperBound...].dropFirst()
            switch call.method {
            case "POST":
                _shares.insert("7")
                return Self.ocs(#"{"id":"7","url":"\#(Self.shareURL)","expiration":null}"#)
            case "DELETE" where _shares.remove(String(id)) != nil: return Self.ocs("[]")
            case "GET" where _shares.contains(String(id)): return Self.ocs(#"[{"id":"7"}]"#)
            default: return Self.ocs("[]", code: 404, message: "Wrong share ID", http: 404)
            }
        }
        guard call.url.hasPrefix(Self.root + "/") else { return (500, [:], "") }
        let path = String(call.url.dropFirst(Self.root.count + 1))
        switch call.method {
        case "MKCOL":
            guard _folders.insert(path).inserted else { return (405, [:], "") }
            _nextID += 1
            _ids[path] = "\(_nextID)"
            return (201, [:], "")
        case "PUT":
            if _files[path] != nil, call.headers["If-None-Match"] == "*" { return (412, [:], "") }
            _files[path] = data
            _nextID += 1
            _ids[path] = "\(_nextID)"
            return (201, [:], "")
        case "COPY":
            guard let source = _files[path] else { return (404, [:], "") }
            guard let to = call.headers["Destination"], to.hasPrefix(Self.root + "/") else { return (502, [:], "") }
            let target = String(to.dropFirst(Self.root.count + 1))
            guard _folders.contains((target as NSString).deletingLastPathComponent) else { return (409, [:], "") }
            if _files[target] != nil, call.headers["Overwrite"] == "F" { return (412, [:], "") }
            _files[target] = source
            _nextID += 1
            _ids[target] = "\(_nextID)"
            return (201, [:], "")
        case "PROPFIND":
            func entry(_ path: String) -> String {
                Self.entry(
                    href: "/remote.php/dav/files/user%201/" + path + (_folders.contains(path) ? "/" : ""),
                    id: _ids[path] ?? "42", size: _files[path]?.count ?? 0, isFolder: _folders.contains(path),
                    modified: _modified[path] ?? Self.day)
            }
            guard _files[path] != nil || _folders.contains(path) else { return (404, [:], "") }
            var entries = [path]
            if call.headers["Depth"] == "1" {
                entries += (Array(_files.keys) + _folders).filter {
                    $0.hasPrefix(path + "/") && !$0.dropFirst(path.count + 1).contains("/")
                }.sorted()
            }
            return (207, [:], Self.multistatus(entries.map(entry)))
        case "DELETE":  // a folder goes with everything in it, as on a real server
            guard _files[path] != nil || _folders.contains(path) else { return (404, [:], "") }
            _files = _files.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
            _folders = _folders.filter { $0 != path && !$0.hasPrefix(path + "/") }
            return (204, [:], "")
        default: return (500, [:], "")
        }
    }

    static func properties(id: String, size: Int) -> String {
        multistatus([entry(href: "/x", id: id, size: size, isFolder: false)])
    }
    static func entry(href: String, id: String, size: Int, isFolder: Bool, modified: Date = day) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .gmt
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return """
        <d:response><d:href>\(href)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><oc:size>\(size)</oc:size>
        <d:getlastmodified>\(format.string(from: modified))</d:getlastmodified>
        <d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }
    static func multistatus(_ entries: [String]) -> String {
        #"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">"# + entries.joined() + "</d:multistatus>"
    }
}

/// Time that passes only while something sleeps.
final class FakeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    var slept: Double { lock.withLock { seconds } }
    /// From then on a sleep only ends by being cancelled.
    var stopsAt = Double.infinity
    /// Called after each sleep.
    var onSleep: (@Sendable (Double) -> Void)?
    var time: NextcloudTime {
        NextcloudTime(now: { Date(timeIntervalSince1970: 1_800_000_000 + self.slept) }, sleep: { duration in
            try Task.checkCancellation()
            let now = self.lock.withLock {
                self.seconds += Double(duration.components.seconds)
                return self.seconds
            }
            self.onSleep?(now)
            if now >= self.stopsAt { try await Task.sleep(for: .seconds(600)) }
            await Task.yield()
        })
    }
}

/// Answers the questions a share asks, and keeps everything shown.
@MainActor final class LinkContext: ActionContext {
    var logs: [String] = [], presented: [String] = [], notices: [String] = []
    var copied: [String] = []
    var confirms: [String] = []
    var confirmAnswer = true
    /// Used up first, one per question.
    var answers: [Bool] = []
    var passwords: [LinkPassword?] = []
    var asked: [(needsEndDate: Bool, maxDays: Int?, problem: String?)] = []
    func share(_ urls: [URL]) {}
    func log(_ message: String) { logs.append(message) }
    func present(_ error: any Error) { presented.append(error.localizedDescription) }
    func chooseApplication() async -> URL? { nil }
    var libraryRoot: URL?
    func addCloudFolder() async {}
    func confirm(_ question: String, detail: String, button: String) async -> Bool {
        confirms.append(question + " " + detail)
        return answers.isEmpty ? confirmAnswer : answers.removeFirst()
    }
    /// Answers to questions with more than one button, and those buttons.
    var choices: [Int?] = [], buttons: [[String]] = []
    func choose(_ question: String, detail: String, buttons: [String]) async -> Int? {
        confirms.append(question + " " + detail)
        self.buttons.append(buttons)
        return choices.isEmpty ? nil : choices.removeFirst()
    }
    func askLinkPassword(maxDays: Int?, problem: String?) async -> LinkPassword? {
        asked.append((maxDays != nil, maxDays, problem))
        return passwords.isEmpty ? nil : passwords.removeFirst()
    }
    func copyLink(_ text: String, notice: String) {
        copied.append(text)
        notices.append(notice)
    }
    func notifyBriefly(_ message: String) { notices.append(message) }
    func cloudFoldersChanged() {}
    var settingsShown = 0
    func showSharingSettings() { settingsShown += 1 }
}
