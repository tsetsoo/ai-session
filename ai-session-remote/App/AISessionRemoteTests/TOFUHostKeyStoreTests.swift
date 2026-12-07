import AISessionCore
import Crypto
import NIOSSH
import XCTest

#if os(macOS)
@testable import AI_Session_Remote
#else
@testable import AISessionRemote
#endif

final class InMemoryHostKeyPinStorage: HostKeyPinStorage {
    struct Failure: Error {}
    private var map: [String: String] = [:]
    var failLoads = false
    var failSaves = false
    /// A stored blob that doesn't decode, as `KeychainHostKeyPinStorage` reports it, until a save.
    var corrupt = false

    func load() throws -> [String: String] {
        if failLoads { throw Failure() }
        if corrupt { throw KeychainPrivateKeyStoreError.invalidData }
        return map
    }

    func save(_ map: [String: String]) throws {
        if failSaves { throw Failure() }
        corrupt = false
        self.map = map
    }
}

final class TOFUHostKeyStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "TOFUHostKeyStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func randomPublicKey() -> NIOSSHPublicKey {
        NIOSSHPrivateKey(ed25519Key: .init()).publicKey
    }

    func testFirstUseIsTrusted() {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testSameKeyOnRepeatConnectionIsTrusted() {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        let key = randomPublicKey()
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: key))
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: key))
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: key))
    }

    func testMismatchedKeyIsRejected() {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        let first = randomPublicKey()
        let second = randomPublicKey()
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: first))
        XCTAssertFalse(store.evaluate(hostID: "host:22", publicKey: second))
        // The stored fingerprint should not have been clobbered by the rejected attempt.
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: first))
    }

    func testDifferentHostIDsAreIndependent() {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        let a = randomPublicKey()
        let b = randomPublicKey()
        XCTAssertTrue(store.evaluate(hostID: "a.example:22", publicKey: a))
        XCTAssertTrue(store.evaluate(hostID: "b.example:22", publicKey: b))
        XCTAssertFalse(store.evaluate(hostID: "a.example:22", publicKey: b))
    }

    private let legacyKey = "com.aisessionremote.sshHostKeyFingerprints"

    func testMigratesLegacyDefaultsIntoStorageAndRemovesTheDefaultsKey() throws {
        let key = randomPublicKey()
        let fingerprint = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
            .fingerprint(of: key)
        defaults.set(["host:22": fingerprint], forKey: legacyKey)
        let storage = InMemoryHostKeyPinStorage()
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)

        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: key))
        XCTAssertEqual(try storage.load(), ["host:22": fingerprint])
        XCTAssertNil(defaults.object(forKey: legacyKey))
        XCTAssertFalse(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testMigrationDoesNotOverwriteStoredPins() throws {
        let storage = InMemoryHostKeyPinStorage()
        try storage.save(["a:22": "stored"])
        defaults.set(["a:22": "legacy", "b:22": "legacy-b"], forKey: legacyKey)
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)

        _ = store.evaluate(hostID: "a:22", publicKey: randomPublicKey())
        XCTAssertEqual(try storage.load(), ["a:22": "stored"])
        XCTAssertNil(defaults.object(forKey: legacyKey))
    }

    func testLegacyDefaultsKeptWhenSaveFails() {
        defaults.set(["a:22": "legacy"], forKey: legacyKey)
        let storage = InMemoryHostKeyPinStorage()
        storage.failSaves = true
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)

        _ = store.evaluate(hostID: "a:22", publicKey: randomPublicKey())
        XCTAssertNotNil(defaults.object(forKey: legacyKey))
    }

    func testFailsClosedWhenStorageCannotBeRead() {
        let storage = InMemoryHostKeyPinStorage()
        storage.failLoads = true
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)
        XCTAssertFalse(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testForgetStartsOverWhenThePinsAreCorrupt() throws {
        let storage = InMemoryHostKeyPinStorage()
        try storage.save(["other:22": "pinned"])
        storage.corrupt = true
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)
        // Fails closed while the blob can't be read...
        XCTAssertFalse(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
        // ...and "Forget host key" recovers: the map starts over.
        store.forget(hostID: "host:22")
        XCTAssertEqual(try storage.load(), [:])
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testForgetKeepsThePinsWhenTheKeychainCannotBeRead() throws {
        let storage = InMemoryHostKeyPinStorage()
        try storage.save(["host:22": "pinned"])
        storage.failLoads = true
        TOFUHostKeyStore(storage: storage, legacyDefaults: defaults).forget(hostID: "host:22")
        storage.failLoads = false
        XCTAssertEqual(try storage.load(), ["host:22": "pinned"])
    }

    func testForgetRemovesThePin() {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
        store.forget(hostID: "host:22")
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testForgettingInSettingsRequiresApprovalAndPreservesOtherPins() throws {
        let storage = InMemoryHostKeyPinStorage()
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)
        let otherKey = randomPublicKey()
        let replacement = try NIOSSHPublicKey(openSSHPublicKey:
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea"
        )
        XCTAssertTrue(store.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
        XCTAssertTrue(store.evaluate(hostID: "other:22", publicKey: otherKey))

        try store.requireConfirmation(hostID: "host:22")
        let restarted = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)
        guard case .confirmationRequired(let confirmation) = restarted.decision(hostID: "host:22", publicKey: replacement) else {
            return XCTFail("Expected explicit approval")
        }
        XCTAssertEqual(confirmation.fingerprint, "SHA256:bbXpuKG6zhzdmnxq256TlqzFBzRl2f6OOg722cYNbU8")
        XCTAssertFalse(restarted.evaluate(hostID: "host:22", publicKey: replacement))
        XCTAssertTrue(restarted.evaluate(hostID: "other:22", publicKey: otherKey))

        try restarted.confirm(confirmation)
        XCTAssertTrue(restarted.evaluate(hostID: "host:22", publicKey: replacement))
        XCTAssertFalse(restarted.evaluate(hostID: "host:22", publicKey: randomPublicKey()))
    }

    func testSecondForgetInvalidatesAnEarlierConfirmation() throws {
        let store = TOFUHostKeyStore(storage: InMemoryHostKeyPinStorage(), legacyDefaults: defaults)
        let key = randomPublicKey()
        try store.requireConfirmation(hostID: "host:22")
        guard case .confirmationRequired(let confirmation) = store.decision(hostID: "host:22", publicKey: key) else {
            return XCTFail("Expected explicit approval")
        }

        try store.requireConfirmation(hostID: "host:22")
        XCTAssertThrowsError(try store.confirm(confirmation))
        XCTAssertFalse(store.evaluate(hostID: "host:22", publicKey: key))
    }

    func testForgettingInSettingsDoesNotReplaceAnUnreadablePinMap() throws {
        let storage = InMemoryHostKeyPinStorage()
        try storage.save(["other:22": "pinned"])
        storage.corrupt = true
        let store = TOFUHostKeyStore(storage: storage, legacyDefaults: defaults)

        XCTAssertThrowsError(try store.requireConfirmation(hostID: "host:22"))

        storage.corrupt = false
        XCTAssertEqual(try storage.load(), ["other:22": "pinned"])
    }
}
