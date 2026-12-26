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
