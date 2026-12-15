import Foundation
import Testing
@testable import LoupeFeatures

@MainActor @Suite struct NextcloudLoginTests {
    let server = FakeNextcloud()
    let secrets = MemorySecrets()
    let time = FakeTime()

    private final class Opened { var urls: [String] = [] }
    private let opened = Opened()

    private func makeNextcloud() -> Nextcloud {
        Nextcloud(secrets: secrets, transport: server, time: time.time, open: { [opened] in opened.urls.append($0.absoluteString) })
    }

    /// The server's answers while signing in: approved after `waits` polls.
    private func signIn(
        login: String = "https://cloud.example.com/index.php/login/v2/flow/LOGINTOKEN",
        poll: String = "https://cloud.example.com/index.php/login/v2/poll",
        server returned: String = "https://cloud.example.com", waits: Int = 2
    ) {
        server.answer = { [server] call in
            if call.url.hasSuffix("/index.php/login/v2") {
                return (200, [:], #"{"poll":{"token":"POLLTOKEN","endpoint":"\#(poll)"},"login":"\#(login)"}"#)
            }
            guard call.url.hasSuffix("/poll") else { return nil }
            guard server.calls("POST", "/poll").count > waits else { return (404, [:], "[]") }
            return (200, [:], #"{"server":"\#(returned)","loginName":"login@example.com","appPassword":"app-key-secret"}"#)
        }
    }

    @Test func connectsOnceApprovedInTheBrowser() async throws {
        signIn()
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: " cloud.example.com/ ")
        #expect(nextcloud.problem == nil)
        #expect(nextcloud.account == FakeNextcloud.account)  // the user id, not the login name
        #expect(opened.urls == ["https://cloud.example.com/index.php/login/v2/flow/LOGINTOKEN"])
        let start = try #require(server.calls.first)
        #expect(start.method == "POST" && start.url == "https://cloud.example.com/index.php/login/v2")
        #expect(start.headers["User-Agent"] == "Loupe" && start.headers["Authorization"] == nil)
        let polls = server.calls("POST", "/poll")
        #expect(polls.count == 3 && polls.allSatisfy { $0.body == "token=POLLTOKEN" && $0.headers["Authorization"] == nil })
        #expect(server.calls("GET", "/cloud/user").first?.headers["OCS-APIRequest"] == "true")

        // After a relaunch it is still connected, from the key store alone.
        let again = makeNextcloud()
        #expect(again.account == nil)
        await again.load()
        #expect(again.account == FakeNextcloud.account)
    }

    @Test(arguments: [
        ("cloud.example.com", "https://cloud.example.com"),
        ("https://cloud.example.com/", "https://cloud.example.com"),
        ("cloud.example.com/nextcloud/", "https://cloud.example.com/nextcloud"),
        ("https://cloud.example.com:8443/nc/index.php/apps/files?dir=/", "https://cloud.example.com:8443/nc"),
        ("https://someone:pw@cloud.example.com", "https://cloud.example.com"),
    ])
    func addressesAreCompleted(typed: String, server: String) throws {
        #expect(try NextcloudLogin.server(fromTyped: typed) == server)
    }

    @Test(arguments: ["", "   ", "http://cloud.example.com", "ftp://cloud.example.com", "https://"])
    func otherAddressesAreRefused(typed: String) async {
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: typed)
        #expect(nextcloud.problem != nil && nextcloud.account == nil && server.calls.isEmpty)
    }

    @Test(arguments: [
        "http://cloud.example.com/x", "https://evil.example.net/x", "https://cloud.example.com@evil.example.net/x",
        "https://cloud.example.com.evil.example.net/x", "https://cloud.example.com:444/x", "file:///etc/passwd",
    ])
    func addressesOnAnotherServerAreRefused(bad: String) async {
        // The page for the browser, and where Loupe polls: refused before either is used.
        for (login, poll) in [(bad, nil), (nil, bad)] as [(String?, String?)] {
            signIn(login: login ?? "https://cloud.example.com/login", poll: poll ?? "https://cloud.example.com/poll")
            let before = server.calls.count
            let nextcloud = makeNextcloud()
            await nextcloud.connect(to: "cloud.example.com")
            #expect(nextcloud.account == nil && nextcloud.problem != nil)
            #expect(opened.urls.isEmpty && server.calls.count == before + 1)
        }
        // The server the key is for: the key is revoked where it was made, and sent nowhere else.
        signIn(server: bad, waits: 0)
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: "cloud.example.com")
        #expect(nextcloud.account == nil && nextcloud.problem != nil && secrets.data == nil)
        #expect(server.calls("DELETE", "https://cloud.example.com/ocs/v2.php/core/apppassword").count == 1)
        #expect(server.calls.allSatisfy { $0.url.hasPrefix("https://cloud.example.com/") })
    }

    @Test func aRedirectIsNotFollowedButNamed() async {
        server.answer = { _ in (301, ["Location": "https://www.example.com/nc/index.php/login/v2?x=SECRET"], "") }
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: "cloud.example.com")
        #expect(server.calls.count == 1 && nextcloud.account == nil)
        #expect(nextcloud.problem?.contains("https://www.example.com/nc") == true)
        #expect(nextcloud.problem?.contains("SECRET") == false)
    }

    @Test func givesUpAfterTwentyMinutes() async {
        signIn(waits: .max)
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: "cloud.example.com")
        #expect(nextcloud.account == nil && nextcloud.problem?.contains("20 minutes") == true)
        #expect((1200...1210).contains(time.slept))
    }

    @Test func aLostConnectionWhileWaitingIsNotTheEnd() async {
        signIn(waits: 0)
        let normal = server.answer!
        server.answer = { [server] call in
            if call.url.hasSuffix("/poll"), server.calls("POST", "/poll").count < 3 { throw URLError(.networkConnectionLost) }
            return try normal(call)
        }
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: "cloud.example.com")
        #expect(nextcloud.account != nil)
    }

    @Test func waitingCanBeCancelled() async {
        signIn(waits: .max)
        let nextcloud = makeNextcloud()
        time.stopsAt = 10
        time.onSleep = { seconds in
            if seconds >= 10 { Task { @MainActor in nextcloud.cancelConnecting() } }
        }
        await nextcloud.connect(to: "cloud.example.com")
        #expect(nextcloud.account == nil && nextcloud.problem == nil && !nextcloud.isConnecting)
        #expect(time.slept == 10)
    }

    @Test func aKeyThatCantBeKeptIsRevoked() async {
        signIn(waits: 0)
        secrets.error = SecretStoreError(status: -1)
        let nextcloud = makeNextcloud()
        await nextcloud.connect(to: "cloud.example.com")
        #expect(nextcloud.account == nil && nextcloud.problem != nil)
        #expect(server.calls("DELETE", "/core/apppassword").count == 1)
    }

    @Test func disconnectRevokesTheKey() async throws {
        let nextcloud = makeNextcloud()
        try nextcloud.use(FakeNextcloud.account)
        await nextcloud.disconnect()
        #expect(server.calls.map(\.url) == ["https://cloud.example.com/ocs/v2.php/core/apppassword"])
        #expect(server.calls.first?.method == "DELETE")
        #expect(nextcloud.account == nil && nextcloud.problem == nil)
        #expect(!String(decoding: secrets.data ?? Data(), as: UTF8.self).contains("app-key-secret"))
    }

    @Test func disconnectForgetsTheKeyEvenOffline() async throws {
        let nextcloud = makeNextcloud()
        try nextcloud.use(FakeNextcloud.account)
        server.answer = { _ in throw URLError(.notConnectedToInternet) }
        await nextcloud.disconnect()
        #expect(nextcloud.account == nil && nextcloud.problem?.contains("couldn't be revoked") == true)
        #expect(!String(decoding: secrets.data ?? Data(), as: UTF8.self).contains("app-key-secret"))
    }
}

/// The real transport's session, with a stand-in for the network.
@Suite(.serialized) struct HTTPTransportTests {
    final class Redirecting: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var hosts: [String] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.hosts.append(request.url!.host()!)
            let redirect = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://evil.example.net/"])!
            var next = request
            next.url = URL(string: "https://evil.example.net/")
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test func redirectsAreHandedBackNotFollowed() async throws {
        Redirecting.hosts = []
        let configuration = URLSessionTransport.configuration
        configuration.protocolClasses = [Redirecting.self]
        var request = URLRequest(url: URL(string: "https://cloud.example.com/x")!)
        request.setValue("Basic abc", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSessionTransport(configuration: configuration).send(request, file: nil)
        #expect(response.statusCode == 302)
        #expect(Redirecting.hosts == ["cloud.example.com"])
    }

    @Test func nothingIsKeptOnDisk() {
        let configuration = URLSessionTransport.configuration
        #expect(configuration.urlCache == nil && configuration.httpCookieStorage == nil && configuration.urlCredentialStorage == nil)
    }
}
