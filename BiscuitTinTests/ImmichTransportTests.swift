import XCTest
@testable import BiscuitTin

final class ImmichTransportTests: XCTestCase {
    /// Immich checks its cookie before the header, so a cookie left by one account would decide
    /// whose library a later API key touches.
    func testSignInCookieIsNotSentWithALaterCredential() async throws {
        let server = try LoopbackServer { request in
            request.path == "/api/auth/login"
                ? LoopbackServer.response("201 Created",
                                          headers: ["Set-Cookie: immich_access_token=OLD; Path=/; HttpOnly"],
                                          body: #"{"accessToken":"OLD","userId":"u","userEmail":"a@example.com"}"#)
                : LoopbackServer.response("200 OK", body: #"{"id":"u2","email":"b@example.com"}"#)
        }
        let url = try await server.start()
        defer { server.stop() }

        _ = try await ImmichClient(baseURL: url, credentialProvider: { nil }).login(email: "a", password: "p")
        _ = try await ImmichClient(baseURL: url, credentialProvider: { .apiKey("NEW") }).me()

        let last = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(last.path, "/api/users/me")
        XCTAssertEqual(last.headers["x-api-key"], "NEW")
        XCTAssertNil(last.headers["cookie"])
    }

    func testSigningOutEndsTheSessionOnTheServer() async throws {
        let server = try LoopbackServer { request in
            request.path == "/api/auth/login"
                ? LoopbackServer.response("201 Created", body: #"{"accessToken":"TOK","userEmail":"a@example.com"}"#)
                : LoopbackServer.response("200 OK", body: #"{"id":"u","email":"a@example.com"}"#)
        }
        let url = try await server.start()
        defer { server.stop() }
        let suite = "logout-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let session = ImmichAuthSession(defaults: defaults)
        defer { session.forgetServer(); defaults.removePersistentDomain(forName: suite) }
        let decoder = JSONDecoder()
        let info = ImmichServerInfo(
            baseURL: url,
            version: try decoder.decode(Immich.ServerVersion.self, from: Data(#"{"major":3,"minor":1,"patch":0}"#.utf8)),
            features: try decoder.decode(Immich.ServerFeatures.self, from: Data(#"{"passwordLogin":true,"oauth":false,"oauthAutoLaunch":false}"#.utf8)),
            config: try decoder.decode(Immich.ServerConfig.self, from: Data("{}".utf8)))

        try await session.signIn(server: info, email: "a@example.com", password: "p")
        try XCTSkipIf(session.credential == nil, "the Keychain is not writable here")
        let revocation = session.revokeOnServer()
        session.signOut()
        await revocation?.value
        XCTAssertEqual(server.requests.last?.path, "/api/auth/logout")
        XCTAssertEqual(server.requests.last?.method, "POST")
        XCTAssertEqual(server.requests.last?.headers["authorization"], "Bearer TOK")

        try await session.signIn(server: info, apiKey: "KEY")
        XCTAssertNil(session.revokeOnServer(), "an API key is not a session")
    }

    func testCookiesFromEarlierVersionsAreRemoved() throws {
        let storage = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "cookie-test-" + UUID().uuidString)
        storage.setCookie(try XCTUnwrap(HTTPCookie(properties: [
            .name: "immich_access_token", .value: "OLD", .domain: "s.example.com", .path: "/"])))
        XCTAssertEqual(storage.cookies?.count, 1)
        ImmichTransport.closeCookieStore(storage)
        XCTAssertEqual(storage.cookies?.count, 0)
        XCTAssertNil(ImmichTransport.session.configuration.httpCookieStorage)
    }
}
