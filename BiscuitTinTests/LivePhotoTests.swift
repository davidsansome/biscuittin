import AVFoundation
import GRDB
import XCTest
@testable import BiscuitTin

/// Live Photo videos: their own upload queue, and staying paired through edits (DESIGN.md §23).
final class LivePhotoTests: XCTestCase {

    private var databaseURL: URL!
    private var database: AppDatabase!
    private var recorder: RequestRecorder!
    private let now = Date(timeIntervalSince1970: 1_000_000)

    override func setUpWithError() throws {
        databaseURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("live-photo-\(UUID().uuidString).sqlite")
        database = AppDatabase(fileURL: databaseURL)
        recorder = RequestRecorder()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: databaseURL)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func write<T>(_ body: (Database) throws -> T) throws -> T {
        try database.writer().write(body)
    }

    private func seed(_ id: String, _ state: BackupStateRecord.State = .uploaded, immichID: String? = nil,
                      serverMotion: String? = nil) throws {
        try write { db in
            try BackupStateRecord(localIdentifier: id, checksumHex: "sum-\(id)", state: state).insert(db)
            guard let immichID else { return }
            try db.execute(sql: "INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES (?, ?, ?)",
                           arguments: ["sum-\(id)", id, immichID])
            var record = RemoteAssetRecord(placeholderID: immichID)
            record.checksumHex = "sum-\(id)"
            record.fileName = "IMG_1.HEIC"
            record.livePhotoVideoID = serverMotion
            try record.insert(db)
        }
    }

    private func scan(_ ids: [String]) throws {
        let rows = ids.map { BackupQueue.LibraryRow(identifier: $0, created: now, modified: nil, kind: .livePhoto) }
        _ = try write { try BackupQueue.applyLibraryScan($0, rows: rows, anchor: nil, now: self.now) }
    }

    private func state(_ id: String) throws -> MotionQueue.State? {
        try write { try MotionQueue.entry($0, id)?.state }
    }

    private func makeService() -> RemoteLibraryService {
        let client = ImmichClient(baseURL: URL(string: "https://s.example.com")!,
                                  session: StubURLProtocol.makeSession(recorder), tokenProvider: { "tok" })
        return RemoteLibraryService(
            database: database,
            session: ImmichAuthSession(defaults: UserDefaults(suiteName: "live-photo-tests-\(UUID())")!),
            resolver: PHAssetResolver(), exporter: LocalAssetExporter(), clientProvider: { client })
    }

    private static func assetJSON(id: String, motion: String? = nil) -> String {
        """
        {"id":"\(id)","type":"IMAGE","checksum":"qg==","originalFileName":"IMG_1.HEIC",
         "localDateTime":"2026-08-18T10:00:00.000Z","fileCreatedAt":"2026-08-17T23:00:00.000Z",
         "livePhotoVideoId":\(motion.map { "\"\($0)\"" } ?? "null"),"width":400,"height":300,"isTrashed":false}
        """
    }

    private func field(_ name: String, in body: Data?) -> String? {
        let text = String(decoding: body ?? Data(), as: UTF8.self)
        guard let range = text.range(of: "name=\"\(name)\"\r\n\r\n") else { return nil }
        return text[range.upperBound...].components(separatedBy: "\r\n").first
    }

    private func temporaryFile(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: - Queue

    /// Photos backed up before their videos were are queued by an ordinary scan.
    func testScanQueuesOnlyVideosTheServerLacks() throws {
        try seed("Repair", immichID: "r1")
        try seed("Paired", immichID: "r2", serverMotion: "m2")
        try seed("NotUploaded", .pending)
        try scan(["Repair", "Paired", "NotUploaded", "Unseen"])

        XCTAssertEqual(try state("Paired"), .done)
        XCTAssertEqual(try write { try MotionQueue.candidates($0, now: self.now, limit: 10) }, ["Repair"],
                       "a video waits until its still is on the server")
        // Repair's video, plus the two stills still owed.
        XCTAssertEqual(try write { try BackupQueue.counts($0).remaining }, 3)
        XCTAssertEqual(try write { try BackupQueue.actionableCount($0, now: self.now) }, 3)
    }

    func testScanKeepsProgress() throws {
        try seed("A", immichID: "r1")
        try scan(["A"])
        try write { try MotionQueue.markDone($0, "A", motionID: "m1", now: self.now) }
        try scan(["A"])
        XCTAssertEqual(try state("A"), .done)
    }

    func testFailuresBackOffAndCanBeReset() throws {
        try seed("A", immichID: "r1")
        try scan(["A"])
        try write { try MotionQueue.recordFailure($0, "A", error: "boom", now: self.now) }
        XCTAssertEqual(try write { try MotionQueue.candidates($0, now: self.now, limit: 10) }, [])
        XCTAssertEqual(try write { try MotionQueue.candidates($0, now: self.now + 61, limit: 10) }, ["A"])
        XCTAssertEqual(try write { try BackupQueue.counts($0).retrying }, 1)

        try write { try MotionQueue.recordFailure($0, "A", error: "boom", now: self.now, unavailableAfter: 2) }
        XCTAssertEqual(try state("A"), .unavailable)
        try write { try BackupQueue.resetFailures($0) }
        XCTAssertEqual(try write { try MotionQueue.candidates($0, now: self.now, limit: 10) }, ["A"])
    }

    func testOnlyOwedVideosAreClaimedAndOrphansReturn() throws {
        try seed("A", immichID: "r1")
        try scan(["A"])
        XCTAssertTrue(try write { try MotionQueue.markUploading($0, "A", now: self.now) })
        XCTAssertFalse(try write { try MotionQueue.markUploading($0, "A", now: self.now) })
        try write { try MotionQueue.releaseOrphans($0, live: ["A"]) }
        XCTAssertEqual(try state("A"), .uploading)
        try write { try MotionQueue.releaseOrphans($0, live: []) }
        XCTAssertEqual(try state("A"), .owed)
    }

    /// The still can be mid-recording when its video is queued; neither may hide the other.
    func testStillAndVideoTicketsAreDistinct() throws {
        let still = BackgroundUploader.Ticket(localIdentifier: "L", checksumHex: "a", filename: "a", byteCount: 1,
                                              bodyFilename: "a", modifiedBeforeExport: nil)
        var video = still
        video.isMotion = true
        XCTAssertNotEqual(still.key, video.key)
        // A ticket written before Live Photos were supported.
        let old = #"{"localIdentifier":"L","checksumHex":"a","filename":"a","byteCount":1,"bodyFilename":"a"}"#
        XCTAssertEqual(try JSONDecoder().decode(BackgroundUploader.Ticket.self, from: Data(old.utf8)), still)
    }

    // MARK: - Free Up Space

    func testFreeUpSpaceNeedsTheVideoOnTheServer() async throws {
        XCTAssertFalse(FreeUpSpacePlan.isFullyBackedUp(.livePhoto, hasServerMotion: false))
        XCTAssertTrue(FreeUpSpacePlan.isFullyBackedUp(.livePhoto, hasServerMotion: true))
        XCTAssertTrue(FreeUpSpacePlan.isFullyBackedUp(.image, hasServerMotion: false))

        try seed("StillOnly", immichID: "r1")
        try seed("Paired", immichID: "r2", serverMotion: "m2")
        let paired = try await makeService().localIdentifiersWithServerMotion()
        XCTAssertEqual(paired, ["Paired"])
    }

    // MARK: - Replacement

    private func replace(motion: ReplacementMotion, uploads: [String]) async throws {
        try seed("L1", immichID: "old", serverMotion: "m-old")
        try scan(["L1"])
        await recorder.stub(method: "GET", path: "/api/assets/old", json: Self.assetJSON(id: "old", motion: "m-old"))
        for json in uploads { await recorder.enqueue(method: "POST", path: "/api/assets", json: json, status: 201) }
        for id in ["new", "m-new"] { await recorder.stub(method: "PUT", path: "/api/assets/\(id)", json: "{}") }
        await recorder.stub(method: "GET", path: "/api/assets/new", json: Self.assetJSON(id: "new"))
        await recorder.stub(method: "DELETE", path: "/api/assets", json: "", status: 204)
        let service = makeService()
        let record = try await service.record(for: "old")
        try await service.replaceRemoteFile(oldID: "old", fileURL: try temporaryFile("still"),
                                            exportedFilename: "FullSizeRender.heic", record: XCTUnwrap(record),
                                            localIdentifier: "L1", localModifiedAt: now,
                                            width: 300, height: 400, motion: motion)
    }

    private func motionOnRecord(_ id: String) throws -> String? {
        try write { try RemoteAssetRecord.fetchOne($0, key: id)?.livePhotoVideoID }
    }

    func testReplacementUploadsTheVideoFirstAndHidden() async throws {
        try await replace(motion: .file(try temporaryFile("video"), filename: "IMG_1.mov"),
                          uploads: [#"{"id":"m-new","status":"created"}"#, #"{"id":"new","status":"created"}"#])

        let uploads = await recorder.requests.filter { $0.method == "POST" && $0.path == "/api/assets" }
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(field("visibility", in: uploads.first?.body), "hidden")
        XCTAssertEqual(field("livePhotoVideoId", in: uploads.last?.body), "m-new")
        XCTAssertNil(field("visibility", in: uploads.last?.body))
        XCTAssertEqual(try motionOnRecord("new"), "m-new")
        XCTAssertEqual(try state("L1"), .done)
    }

    func testReplacementKeepsTheServersVideoWhenThereIsNoOther() async throws {
        try await replace(motion: .serverCopy, uploads: [#"{"id":"new","status":"created"}"#])
        let upload = await recorder.requests.first { $0.method == "POST" }
        XCTAssertEqual(field("livePhotoVideoId", in: upload?.body), "m-old")
        XCTAssertEqual(try motionOnRecord("new"), "m-old")
    }

    /// The server ignores the fields of an upload it already has.
    func testDuplicateReplacementIsLinkedExplicitly() async throws {
        try await replace(motion: .file(try temporaryFile("video"), filename: "IMG_1.mov"),
                          uploads: [#"{"id":"m-new","status":"created"}"#, #"{"id":"new","status":"duplicate"}"#])
        let links = await recorder.requests.filter { $0.method == "PUT" }
            .compactMap { $0.body.map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertTrue(links.contains(#"{"livePhotoVideoId":"m-new"}"#), "\(links)")
    }

    /// The server pairs by content identifier while reading metadata, and can choose the
    /// video the edit replaced.
    func testServerPairingWithTheOldVideoIsPutBack() async throws {
        try await replace(motion: .file(try temporaryFile("video"), filename: "IMG_1.mov"),
                          uploads: [#"{"id":"m-new","status":"created"}"#, #"{"id":"new","status":"created"}"#])
        let service = makeService()

        try write { try $0.execute(sql: "UPDATE remote_assets SET live_photo_video_id = 'm-old' WHERE immich_id = 'new'") }
        try await service.relinkSupersededMotions()
        XCTAssertEqual(try motionOnRecord("new"), "m-new")

        // Any other video, or none, is someone's own choice.
        for other in ["m-other", nil] {
            try write { try $0.execute(sql: "UPDATE remote_assets SET live_photo_video_id = ? WHERE immich_id = 'new'",
                                       arguments: [other]) }
            try await service.relinkSupersededMotions()
            XCTAssertEqual(try motionOnRecord("new"), other)
        }
    }

    // MARK: - Rotating the video

    func testRotatedVideoIsStillHalfOfALivePhoto() async throws {
        let identifier = UUID().uuidString
        let still = try LivePhotoFixture.makeStill(type: .jpeg, identifier: identifier)
        let video = try await LivePhotoFixture.makeVideo(identifier: identifier)

        let rotated = try await MotionRotator().rotateRemoteOriginal(fileURL: video, clockwise: true)

        let asset = AVURLAsset(url: rotated)
        let track = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .video).first)
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        XCTAssertEqual(shown.size, CGSize(width: 600, height: 800))
        let marks = try await asset.loadTracks(withMediaType: .metadata)
        XCTAssertEqual(marks.count, 1, "marks when the still was taken")

        let rotatedStill = try ImageRotator().rotate(fileURL: still, clockwise: true, preferredUTI: nil)
        _ = try await ShareService.livePhoto(still: rotatedStill, motion: rotated)
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    func testMotionFilenameFollowsTheStill() {
        XCTAssertEqual(LocalAssetExporter.motionFilename(still: "IMG_1.HEIC", motion: "FullSizeRender.mov"), "IMG_1.mov")
        XCTAssertEqual(LocalAssetExporter.motionFilename(still: nil, motion: "a.mov"), "a.mov")
    }
}
