import XCTest
@testable import BiscuitTin

/// Refused uploads against a session that has a credential, checked with a real local server.
final class StaleCredentialTests: XCTestCase {
    private var fixture: RemoteFixture!
    private var server: LoopbackServer!
    private var meStatus = "200 OK"

    override func setUp() async throws {
        fixture = try RemoteFixture()
        server = try LoopbackServer { [unowned self] request in
            request.path == "/api/users/me"
                ? LoopbackServer.response(self.meStatus, body: #"{"id":"u","email":"a@example.com"}"#)
                : LoopbackServer.response("404 Not Found")
        }
        let url = try await server.start()
        let decoder = JSONDecoder()
        let info = ImmichServerInfo(
            baseURL: url,
            version: try decoder.decode(Immich.ServerVersion.self, from: Data(#"{"major":3,"minor":1,"patch":0}"#.utf8)),
            features: try decoder.decode(Immich.ServerFeatures.self, from: Data(#"{"passwordLogin":true,"oauth":false,"oauthAutoLaunch":false}"#.utf8)),
            config: try decoder.decode(Immich.ServerConfig.self, from: Data("{}".utf8)))
        try await fixture.session.signIn(server: info, apiKey: "KEY")
        try XCTSkipIf(fixture.session.credential == nil, "the Keychain is not writable here")
    }

    override func tearDown() {
        fixture?.session.forgetServer()
        server?.stop()
        fixture?.tearDown()
    }

    private func refuseUpload(signInID: String?) async {
        let ticket = BackgroundUploader.Ticket(localIdentifier: "L1", checksumHex: "aa", filename: "IMG.JPG", byteCount: 1,
                                               bodyFilename: "x", modifiedBeforeExport: nil, signInID: signInID)
        await fixture.makeEngine().record(.init(ticket: ticket, result: .failure(ImmichError.unauthorized)))
    }

    private var checks: Int { server.requests.filter { $0.path == "/api/users/me" }.count - 1 }   // one at sign-in

    func testA401FromAnEarlierSignInIsIgnored() async {
        meStatus = "401 Unauthorized"
        await refuseUpload(signInID: "earlier")
        XCTAssertNotNil(fixture.session.credential)
        XCTAssertEqual(checks, 0)
    }

    func testADeadCredentialExpiresTheSession() async {
        meStatus = "401 Unauthorized"
        await refuseUpload(signInID: fixture.session.signInID)
        XCTAssertEqual(fixture.session.state, .expired)
    }

    func testAWorkingCredentialSurvivesARefusedUpload() async {
        await refuseUpload(signInID: nil)
        XCTAssertNotNil(fixture.session.credential)
        XCTAssertEqual(checks, 1)
    }

    func testAnUploadOfTheCurrentSignInCounts() async throws {
        try await fixture.database.writer().write { db in
            try BackupStateRecord(localIdentifier: "L1", checksumHex: "aa", state: .uploading).insert(db)
        }
        let ticket = BackgroundUploader.Ticket(localIdentifier: "L1", checksumHex: "aa", filename: "IMG.JPG", byteCount: 1,
                                               bodyFilename: "x", modifiedBeforeExport: nil, signInID: fixture.session.signInID)
        let response = try JSONDecoder().decode(Immich.UploadResponse.self, from: Data(#"{"id":"R1","status":"created"}"#.utf8))
        await fixture.makeEngine().record(.init(ticket: ticket, result: .success(response)))
        let state = try await fixture.backupState("L1")
        XCTAssertEqual(state?.state, "uploaded")
    }

    func testOnlyTheRejectedCredentialExpires() {
        fixture.session.markExpired(ifCredentialMatches: nil)
        fixture.session.markExpired(ifCredentialMatches: .apiKey("OTHER"))
        XCTAssertNotNil(fixture.session.credential)
    }
}
