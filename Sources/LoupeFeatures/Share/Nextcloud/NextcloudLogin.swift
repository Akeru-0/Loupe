import Foundation

/// Time as the waiting parts see it; tests let it pass at once.
public struct NextcloudTime: Sendable {
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public static var real: NextcloudTime { NextcloudTime() }
}

/// Nextcloud's Login Flow v2: the user approves Loupe in the browser, and Loupe receives a key of its own.
struct NextcloudLogin: Sendable {
    /// As typed, completed by `server(fromTyped:)`.
    let server: String
    let transport: any HTTPTransport
    let time: NextcloudTime

    private struct Start: Decodable {
        struct Poll: Decodable { var token: String, endpoint: String }
        var poll: Poll
        var login: String
    }
    private struct Approved: Decodable { var server: String, loginName: String, appPassword: String }

    /// `open` shows the page to approve Loupe on. The account has no user id yet.
    func run(open: @MainActor (URL) -> Void) async throws -> NextcloudAccount {
        let (status, data) = try await NextcloudAPI.send(
            NextcloudAPI.request("POST", server + "/index.php/login/v2"), over: transport)
        guard status == 200 else { throw NextcloudError.http(status) }
        guard let start = try? JSONDecoder().decode(Start.self, from: data) else { throw NextcloudError.unexpectedAnswer }
        let page = try checked(start.login), endpoint = try checked(start.poll.endpoint)
        await open(page)

        var poll = try NextcloudAPI.request("POST", endpoint.absoluteString)
        NextcloudAPI.setForm([("token", start.poll.token)], on: &poll)
        let deadline = time.now() + 20 * 60  // as long as the server keeps the token
        while time.now() < deadline {
            try await time.sleep(.seconds(2))
            let answer: (status: Int, data: Data)
            do {
                answer = try await NextcloudAPI.send(poll, over: transport)
            } catch is URLError {
                try Task.checkCancellation()
                continue  // offline for a moment, or the Mac slept
            }
            if answer.status == 404 { continue }  // not yet
            guard answer.status == 200 else { throw NextcloudError.http(answer.status) }
            guard let approved = try? JSONDecoder().decode(Approved.self, from: answer.data) else {
                throw NextcloudError.unexpectedAnswer
            }
            var account = NextcloudAccount(
                server: server, loginName: approved.loginName, userID: "", appPassword: approved.appPassword)
            do {
                _ = try checked(approved.server)
                account.server = try Self.server(fromTyped: approved.server)
            } catch {
                // Not to be used, so it shouldn't stay valid.
                await Self.revoke(account, over: transport)
                throw error
            }
            return account
        }
        throw NextcloudError.notApproved
    }

    /// Also when this task was cancelled. A failure changes nothing for the caller.
    static func revoke(_ account: NextcloudAccount, over transport: any HTTPTransport) async {
        await Task { try? await NextcloudAPI(account: account, transport: transport).revokeKey() }.value
    }

    /// Only https addresses on the server the user typed are used.
    private func checked(_ address: String) throws -> URL {
        let typed = URL(string: server)
        let host = typed?.host() ?? server
        guard let url = URL(string: address) else { throw NextcloudError.unexpectedAnswer }
        guard url.host()?.lowercased() == host.lowercased() else { throw NextcloudError.foreignAddress(host) }
        guard url.scheme?.lowercased() == "https" else { throw NextcloudError.insecure(host) }
        guard url.port ?? 443 == typed?.port ?? 443 else { throw NextcloudError.foreignAddress(host) }
        return url
    }

    /// "cloud.example.com/nextcloud/" → "https://cloud.example.com/nextcloud". Also takes an address copied from the
    /// browser, with the page after `/index.php`.
    static func server(fromTyped text: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
            let host = parts.host, !host.isEmpty
        else { throw NextcloudError.invalidAddress }
        guard parts.scheme?.lowercased() == "https" else { throw NextcloudError.insecure(host) }
        parts.scheme = "https"
        (parts.user, parts.password, parts.query, parts.fragment) = (nil, nil, nil, nil)
        var path = parts.path
        for page in ["/index.php", "/remote.php", "/ocs/"] {
            if let range = path.range(of: page) { path = String(path[..<range.lowerBound]) }
        }
        while path.hasSuffix("/") { path.removeLast() }
        parts.path = path
        guard let server = parts.string else { throw NextcloudError.invalidAddress }
        return server
    }
}
