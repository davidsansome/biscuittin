import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import BiscuitTin

/// An Immich server held in memory, for tests where what matters is what ends up on the server.
/// It answers as v3.1.0 does for the calls it knows: deletes trash, a batch delete naming an
/// unknown asset is refused whole, and bytes it already has are a duplicate even in the trash.
final class FakeImmichServer: @unchecked Sendable {
    struct Asset {
        var checksum: String
        var isTrashed = false
        var motionID: String?
        var file = Data()
    }

    private let lock = NSLock()
    private var assets: [String: Asset] = [:]
    private var log: [String] = []
    private var uploads = 0
    private var copies: [[String]] = []
    private var syncs = 0
    private var _isOffline = false
    private var _uploadDelay = 0.0
    private var _syncDelay = 0.0
    private var _syncLines: [String] = []
    private var failures: [(method: String, path: String, status: Int)] = []

    var isOffline: Bool {
        get { lock.withLock { _isOffline } }
        set { lock.withLock { _isOffline = newValue } }
    }
    /// How long each upload's response is held back once the server has the file.
    var uploadDelay: Double {
        get { lock.withLock { _uploadDelay } }
        set { lock.withLock { _uploadDelay = newValue } }
    }
    var syncDelay: Double {
        get { lock.withLock { _syncDelay } }
        set { lock.withLock { _syncDelay = newValue } }
    }
    var syncLines: [String] {
        get { lock.withLock { _syncLines } }
        set { lock.withLock { _syncLines = newValue } }
    }
    var requests: [String] { lock.withLock { log } }
    var uploadsStarted: Int { lock.withLock { uploads } }
    var syncsStarted: Int { lock.withLock { syncs } }
    /// Ids outside the trash.
    var live: [String] { lock.withLock { assets.filter { !$0.value.isTrashed }.keys.sorted() } }
    var trashed: [String] { lock.withLock { assets.filter(\.value.isTrashed).keys.sorted() } }

    func add(_ id: String, _ asset: Asset) { lock.withLock { assets[id] = asset } }
    func asset(_ id: String) -> Asset? { lock.withLock { assets[id] } }
    func trash(_ id: String) { lock.withLock { assets[id]?.isTrashed = true } }
    /// Source and target of each copy of an asset's details.
    var detailCopies: [[String]] { lock.withLock { copies } }
    func purge(_ id: String) { lock.withLock { assets[id] = nil } }
    func setMotion(_ motionID: String, of id: String) { lock.withLock { assets[id]?.motionID = motionID } }
    /// Answers the next matching request with `status`.
    func failNext(_ method: String, _ path: String, status: Int) {
        lock.withLock { failures.append((method, path, status)) }
    }

    func waitForUploads(_ count: Int) async throws { try await wait { self.uploadsStarted >= count } }
    func waitForSyncs(_ count: Int) async throws { try await wait { self.syncsStarted >= count } }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("the fake server never saw the expected request")
    }

    fileprivate func answer(_ request: URLRequest, body: Data) -> (status: Int, body: Data, delay: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard !_isOffline else { return nil }
        let method = request.httpMethod ?? "GET"
        let path = request.url!.path
        log.append("\(method) \(path)")

        func json(_ text: String, status: Int = 200, delay: Double = 0) -> (Int, Data, Double) {
            (status, Data(text.utf8), delay)
        }
        if let index = failures.firstIndex(where: { $0.method == method && $0.path == path }) {
            return json("{}", status: failures.remove(at: index).status)
        }
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let ids = object["ids"] as? [String] ?? []

        switch (method, path) {
        case ("POST", "/api/assets"):
            uploads += 1
            let checksum = request.value(forHTTPHeaderField: "x-immich-checksum") ?? ""
            if let existing = assets.first(where: { $0.value.checksum == checksum }) {
                return json(#"{"id":"\#(existing.key)","status":"duplicate"}"#, delay: _uploadDelay)
            }
            let id = "new\(uploads)"
            assets[id] = Asset(checksum: checksum, file: Self.jpeg(in: body))
            return json(#"{"id":"\#(id)","status":"created"}"#, status: 201, delay: _uploadDelay)
        case ("PUT", "/api/assets/copy"):
            copies.append([object["sourceId"], object["targetId"]].compactMap { $0 as? String })
            return json("", status: 204)
        case ("DELETE", "/api/assets"):
            guard ids.allSatisfy({ assets[$0] != nil }) else {
                return json(#"{"message":"Not found or no asset.delete access"}"#, status: 400)
            }
            for id in ids { assets[id]?.isTrashed = true }
            return json("", status: 204)
        case ("POST", "/api/trash/restore/assets"):
            for id in ids { assets[id]?.isTrashed = false }
            return json(#"{"count":\#(ids.count)}"#)
        case ("POST", "/api/assets/bulk-upload-check"):
            let results = (object["assets"] as? [[String: String]] ?? []).map { item -> String in
                guard let match = assets.first(where: { $0.value.checksum == item["checksum"] }) else {
                    return #"{"id":"\#(item["id"]!)","action":"accept"}"#
                }
                return """
                    {"id":"\(item["id"]!)","action":"reject","reason":"duplicate",\
                    "assetId":"\(match.key)","isTrashed":\(match.value.isTrashed)}
                    """
            }
            return json("{\"results\":[\(results.joined(separator: ","))]}")
        case ("POST", "/api/sync/stream"):
            syncs += 1
            return json(_syncLines.joined(separator: "\n"), delay: _syncDelay)
        case ("GET", _) where path.hasPrefix("/api/assets/"):
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count >= 3, let asset = assets[parts[2]] else {
                return json(#"{"message":"Not found or no asset.read access"}"#, status: 400)
            }
            if parts.last == "original" { return (200, asset.file, 0) }
            let motion = asset.motionID.map { "\"\($0)\"" } ?? "null"
            return json("""
                {"id":"\(parts[2])","type":"IMAGE","checksum":"\(Self.base64(hex: asset.checksum))",
                 "originalFileName":"IMG_1.JPG","localDateTime":"2026-08-18T10:00:00.000Z",
                 "fileCreatedAt":"2026-08-18T10:00:00.000Z","width":1200,"height":900,
                 "duration":"0:00:00.00000","isTrashed":\(asset.isTrashed),"livePhotoVideoId":\(motion)}
                """)
        default:
            return json("{}")
        }
    }

    private static func jpeg(in multipart: Data) -> Data {
        guard let start = multipart.range(of: Data([0xFF, 0xD8, 0xFF])),
              let end = multipart.range(of: Data([0xFF, 0xD9]), options: .backwards) else { return Data() }
        return multipart.subdata(in: start.lowerBound..<end.upperBound)
    }

    /// Tests also use readable names as checksums; those are encoded as they are.
    private static func base64(hex: String) -> String {
        guard hex.count.isMultiple(of: 2), hex.allSatisfy(\.isHexDigit) else { return Data(hex.utf8).base64EncodedString() }
        var bytes = [UInt8]()
        var digits = hex[...]
        while digits.count >= 2 {
            bytes.append(UInt8(digits.prefix(2), radix: 16) ?? 0)
            digits = digits.dropFirst(2)
        }
        return Data(bytes).base64EncodedString()
    }

    /// One `AssetV2` line of a sync, for an asset that is not trashed.
    static func trashedSyncLine(_ id: String, checksumHex: String) -> String {
        let line = syncLine(id, checksumHex: checksumHex)
        let trashed = line.replacingOccurrences(of: #""deletedAt":null"#, with: #""deletedAt":"2026-08-18T10:00:00.000Z""#)
        precondition(trashed != line)
        return trashed
    }

    static func syncLine(_ id: String, checksumHex: String) -> String {
        """
        {"type":"AssetV2","ack":"AssetV2|\(id)","data":{"id":"\(id)","originalFileName":"x.jpg",\
        "checksum":"\(base64(hex: checksumHex))","fileCreatedAt":"2026-08-18T10:00:00.000Z",\
        "fileModifiedAt":null,"localDateTime":"2026-08-18T10:00:00.000Z","duration":null,"type":"IMAGE",\
        "deletedAt":null,"visibility":"timeline","livePhotoVideoId":null,"width":100,"height":100}}
        """
    }
    static let syncComplete = #"{"type":"SyncCompleteV1","ack":"SyncCompleteV1|0003","data":{}}"#
}

private final class FakeImmichProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeImmichServer] = [:]

    /// Keyed by host, so each fixture talks to its own server.
    static func register(_ server: FakeImmichServer?, host: String) {
        lock.withLock { servers[host] = server }
    }

    private var response: DispatchWorkItem?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { response?.cancel() }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
        }
        guard let answer = Self.lock.withLock({ Self.servers[request.url!.host!] })?.answer(request, body: body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let item = DispatchWorkItem { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        response = item
        DispatchQueue.global().asyncAfter(deadline: .now() + answer.delay, execute: item)
    }
}

/// A `RemoteLibraryService` with its own database, talking to a `FakeImmichServer`.
final class RemoteFixture {
    let server = FakeImmichServer()
    let database: AppDatabase
    let client: ImmichClient
    let service: RemoteLibraryService
    let session: ImmichAuthSession
    let defaults: UserDefaults
    let resolver = PHAssetResolver()
    private let directory: URL
    private let host = "\(UUID().uuidString.lowercased()).example.com"
    private let urlSession: URLSession
    private let suiteName = "fixture-\(UUID().uuidString)"

    /// Local identifiers the photo library is to be thought to have.
    var photosHere: Set<String> = [] { didSet { library.photos = photosHere } }
    private final class Library: @unchecked Sendable {
        private let lock = NSLock()
        private var _photos = Set<String>()
        var photos: Set<String> {
            get { lock.withLock { _photos } }
            set { lock.withLock { _photos = newValue } }
        }
    }
    private let library: Library

    init() throws {
        let library = Library()
        self.library = library
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FakeImmichProtocol.register(server, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeImmichProtocol.self]
        urlSession = URLSession(configuration: configuration)
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!,
                                  session: urlSession, tokenProvider: { "tok" })
        self.client = client
        database = AppDatabase(fileURL: directory.appendingPathComponent("test.sqlite"))
        defaults = UserDefaults(suiteName: suiteName)!
        session = ImmichAuthSession(defaults: defaults)
        service = RemoteLibraryService(database: database, session: session, resolver: resolver,
                                       exporter: LocalAssetExporter(),
                                       photosStillHere: { library.photos.intersection($0) },
                                       clientProvider: { client })
    }

    func tearDown() {
        urlSession.invalidateAndCancel()
        FakeImmichProtocol.register(nil, host: host)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Puts an asset on the server and in the cache, linked to `local` when there is one.
    func seed(_ id: String, checksum: String, local: String? = nil, file: Data = Data()) async throws {
        server.add(id, .init(checksum: checksum, file: file))
        var record = RemoteAssetRecord(placeholderID: id)
        record.checksumHex = checksum
        record.fileName = "IMG_1.JPG"
        record.width = 1200
        record.height = 900
        record.captureAt = 1_787_000_000
        let seeded = record
        try await database.writer().write { db in
            try seeded.insert(db)
            try db.execute(sql: "INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES (?, ?, ?)",
                           arguments: [checksum, local, id])
            if let local {
                try BackupStateRecord(localIdentifier: local, checksumHex: checksum, state: .uploaded).insert(db)
                try db.execute(sql: "UPDATE backup_state SET modified_at = 100 WHERE local_identifier = ?",
                               arguments: [local])
            }
        }
    }

    /// Server assets the timeline would show.
    func cached() async throws -> [String] {
        try await database.writer().read { db in
            try String.fetchAll(db, sql: "SELECT immich_id FROM remote_assets WHERE is_trashed = 0 ORDER BY immich_id")
        }
    }

    func backupState(_ local: String) async throws -> BackupStateRecord? {
        try await database.writer().read { db in try BackupStateRecord.fetchOne(db, key: local) }
    }

    func makeStore() async -> TimelineStore {
        let store = TimelineStore(localLibrary: LocalLibraryService(),
                                  bootCache: BootCache(fileURL: directory.appendingPathComponent("boot.bin")),
                                  settings: AppSettings(defaults: defaults))
        await store.attach(remoteLibrary: service)
        return store
    }

    func makeActions(_ store: TimelineStore) async -> PhotoActionService {
        PhotoActionService(timelineStore: store, resolver: resolver, editor: LocalAssetEditor(),
                           imageLoader: await ImageLoader(resolver: resolver), remoteLibrary: service)
    }

    func makeEngine() async -> SyncEngine {
        SyncEngine(database: database, session: session, localLibrary: LocalLibraryService(), resolver: resolver,
                   exporter: LocalAssetExporter(), remoteLibrary: service,
                   settings: AppSettings(defaults: defaults), status: await BackupStatusStore())
    }
}
