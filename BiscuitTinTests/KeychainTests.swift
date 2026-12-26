import Security
import XCTest
@testable import BiscuitTin

final class KeychainTests: XCTestCase {
    private let account = "test-\(UUID().uuidString)"
    private let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

    override func tearDown() { Keychain.remove(account) }

    func testItemsStayOnThisDevice() throws {
        Keychain.set("secret", for: account)
        try XCTSkipIf(Keychain.get(account) == nil, "the Keychain is not writable here")
        XCTAssertEqual(Keychain.accessibility(of: account), thisDeviceOnly)
    }

    func testItemFromAnEarlierVersionIsTightened() throws {
        let status = SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: Log.subsystem,
                                 kSecAttrAccount: account, kSecValueData: Data("secret".utf8),
                                 kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock] as CFDictionary, nil)
        try XCTSkipIf(status != errSecSuccess, "the Keychain is not writable here")
        XCTAssertNotEqual(Keychain.accessibility(of: account), thisDeviceOnly)
        Keychain.tighten(account)
        XCTAssertEqual(Keychain.accessibility(of: account), thisDeviceOnly)
        XCTAssertEqual(Keychain.get(account), "secret")
    }
}
