import XCTest
@testable import BiscuitTin

final class KeyedLockTests: XCTestCase {
    private actor Recorder {
        var events: [String] = []
        func add(_ event: String) { events.append(event) }
    }

    func testSameKeyTakesTurnsAndOtherKeysDoNotWait() async throws {
        let lock = KeyedLock(), recorder = Recorder()
        let first = Task {
            await lock.withLock("a") {
                await recorder.add("first start")
                try? await Task.sleep(for: .milliseconds(300))
                await recorder.add("first end")
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        let second = Task { await lock.withLock("a") { await recorder.add("second") } }
        await lock.withLock("b") { await recorder.add("other") }
        await first.value
        await second.value
        let events = await recorder.events
        XCTAssertEqual(events, ["first start", "other", "first end", "second"])
    }

    func testAThrowReleasesTheKey() async {
        struct Failure: Error {}
        let lock = KeyedLock()
        do { try await lock.withLock("a") { throw Failure() } } catch {}
        let ran = await lock.withLock("a") { true }
        XCTAssertTrue(ran)
    }
}
