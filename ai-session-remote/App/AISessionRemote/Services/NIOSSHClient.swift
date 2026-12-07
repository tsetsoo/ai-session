import AISessionCore
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// Where the trusted host-key fingerprints (host id -> fingerprint) live.
///
/// Both calls throw so a Keychain failure is never mistaken for "no pins": `load` returns an
/// empty map only when nothing is stored yet, and throws `KeychainPrivateKeyStoreError.invalidData`
/// for a stored map it can't decode.
protocol HostKeyPinStorage {
    func load() throws -> [String: String]
    func save(_ map: [String: String]) throws
}

/// Keeps the whole pin map as one JSON-encoded generic-password Keychain item, using the same
/// attributes as `KeychainPrivateKeyStore` (via `KeychainStringStore`): after-first-unlock,
/// this device only, no iCloud sync, so the signed app's access never prompts. Unlike
/// `UserDefaults`, other processes running as the user can't rewrite it.
struct KeychainHostKeyPinStorage: HostKeyPinStorage {
    static let service = "com.aisessionremote.sshHostKeyFingerprints"
    /// Fixed account: there is one map for the whole app.
    static let account = "pins"

    private let store = KeychainStringStore(service: KeychainHostKeyPinStorage.service)

    func load() throws -> [String: String] {
        guard let json = try store.load(account: Self.account) else { return [:] }
        guard let map = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) else {
            throw KeychainPrivateKeyStoreError.invalidData
        }
        return map
    }

    func save(_ map: [String: String]) throws {
        let data = try JSONEncoder().encode(map)
        try store.save(account: Self.account, value: String(decoding: data, as: UTF8.self))
    }
}

/// Trust-on-first-use host key store. Pins live in the Keychain (`HostKeyPinStorage`); pins an
/// older build kept in `UserDefaults` are moved over the first time the store is used.
public struct TOFUHostKeyStore: @unchecked Sendable {
    private static let defaultsKey = "com.aisessionremote.sshHostKeyFingerprints"
    // Pins are base64. A marker occupies the same Keychain slot and survives app restarts.
    private static let confirmationPrefix = "confirm:"
    /// Serializes the read-modify-write of the pin map across store instances.
    private static let lock = NSLock()

    private let storage: HostKeyPinStorage
    private let legacyDefaults: UserDefaults

    init(storage: HostKeyPinStorage = KeychainHostKeyPinStorage(), legacyDefaults: UserDefaults = .standard) {
        self.storage = storage
        self.legacyDefaults = legacyDefaults
    }

    struct Confirmation: Equatable, Sendable {
        let hostID: String
        let fingerprint: String
        fileprivate let pin: String
        fileprivate let marker: String
    }

    enum Decision: Equatable {
        case trusted
        case rejected
        case confirmationRequired(Confirmation)
    }

    enum ConfirmationError: LocalizedError {
        case expired

        var errorDescription: String? {
            "This host-key confirmation expired. Reconnect to check the fingerprint again."
        }
    }

    public func evaluate(hostID: String, publicKey: NIOSSHPublicKey) -> Bool {
        decision(hostID: hostID, publicKey: publicKey) == .trusted
    }

    func decision(hostID: String, publicKey: NIOSSHPublicKey) -> Decision {
        let pin = fingerprint(of: publicKey)
        return Self.lock.withLock {
            do {
                var map = try storedFingerprints()
                if let existing = map[hostID] {
                    if existing.hasPrefix(Self.confirmationPrefix) {
                        guard let fingerprint = Self.openSSHFingerprint(of: publicKey) else { return .rejected }
                        return .confirmationRequired(Confirmation(
                            hostID: hostID, fingerprint: fingerprint, pin: pin, marker: existing
                        ))
                    }
                    return existing == pin ? .trusted : .rejected
                }
                map[hostID] = pin
                try storage.save(map)
                return .trusted
            } catch {
                NSLog("TOFUHostKeyStore: host key pins unavailable, refusing %@: %@", hostID, "\(error)")
                return .rejected
            }
        }
    }

    /// SSH wire-format fingerprint as printed by ssh-keygen -lf. Existing stored pins use
    /// a different digest and keep their original representation for compatibility.
    private static func openSSHFingerprint(of publicKey: NIOSSHPublicKey) -> String? {
        let fields = String(openSSHPublicKey: publicKey).split(separator: " ", maxSplits: 2)
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    public func fingerprint(of publicKey: NIOSSHPublicKey) -> String {
        let serialized = String(openSSHPublicKey: publicKey)
        let digest = SHA256.hash(data: Data(serialized.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Replaces this host's pin with a requirement for explicit confirmation. A new marker
    /// invalidates any prompt left open by an earlier forget operation.
    func requireConfirmation(hostID: String) throws {
        try Self.lock.withLock {
            var map = try storedFingerprints()
            map[hostID] = Self.confirmationPrefix + UUID().uuidString
            try storage.save(map)
        }
        SSHSignInRecord.clear(hostID: hostID)
    }

    /// Stores only the key shown in this prompt, even if a different key is presented on retry.
    func confirm(_ confirmation: Confirmation) throws {
        try Self.lock.withLock {
            var map = try storedFingerprints()
            guard map[confirmation.hostID] == confirmation.marker else {
                if map[confirmation.hostID] == confirmation.pin { return }
                throw ConfirmationError.expired
            }
            map[confirmation.hostID] = confirmation.pin
            try storage.save(map)
        }
        SSHSignInRecord.clear(hostID: confirmation.hostID)
    }

    /// Removes the record for a deleted host.
    ///
    /// A stored map that can't be decoded makes every connection fail closed; forgetting any
    /// host then starts the map over (every host is trusted on first use again), so "Forget host
    /// key" is the way out. Other failures (the Keychain can't be read) change nothing.
    public func forget(hostID: String) {
        SSHSignInRecord.clear(hostID: hostID)
        Self.lock.withLock {
            do {
                var map: [String: String]
                do {
                    map = try storedFingerprints()
                } catch KeychainPrivateKeyStoreError.invalidData {
                    NSLog("TOFUHostKeyStore: host key pins unreadable, starting over while forgetting %@", hostID)
                    try storage.save([:])
                    return
                }
                guard map.removeValue(forKey: hostID) != nil else { return }
                try storage.save(map)
            } catch {
                NSLog("TOFUHostKeyStore: could not forget %@: %@", hostID, "\(error)")
            }
        }
    }

    /// Loads the pins, first moving any legacy `UserDefaults` pins into storage. Storage wins:
    /// legacy pins are copied only when storage is empty, and the legacy key is removed only
    /// once storage holds the data.
    private func storedFingerprints() throws -> [String: String] {
        let stored = try storage.load()
        guard let legacy = legacyDefaults.object(forKey: Self.defaultsKey) else { return stored }
        if stored.isEmpty, let pins = legacy as? [String: String], !pins.isEmpty {
            do {
                try storage.save(pins)
            } catch {
                NSLog("TOFUHostKeyStore: could not migrate legacy pins: %@", "\(error)")
                return pins
            }
            legacyDefaults.removeObject(forKey: Self.defaultsKey)
            return pins
        }
        legacyDefaults.removeObject(forKey: Self.defaultsKey)
        return stored
    }
}

/// The sign-in problem the newest handshake with a host ran into, if any. A terminal's channel
/// fails the same way whether the network, the host's identity or the key was the problem, so
/// the handshake notes sign-in problems here as they happen and the frame words the
/// failure from them. Each handshake starts by checking the host's identity, which replaces
/// whatever an earlier attempt noted.
enum SSHSignInRecord {
    enum Problem: Equatable {
        /// The host's key isn't the one trusted on first use.
        case hostKeyChanged
        case hostKeyConfirmation(TOFUHostKeyStore.Confirmation)
        /// The host turned this device's key down.
        case keyRejected
    }

    private static let lock = NSLock()
    private static var problems: [String: Problem] = [:]

    static func problem(hostID: String) -> Problem? {
        lock.withLock { problems[hostID] }
    }

    static func hostKeyChecked(hostID: String, decision: TOFUHostKeyStore.Decision) {
        lock.withLock {
            switch decision {
            case .trusted: problems[hostID] = nil
            case .rejected: problems[hostID] = .hostKeyChanged
            case .confirmationRequired(let confirmation): problems[hostID] = .hostKeyConfirmation(confirmation)
            }
        }
    }

    static func keyRejected(hostID: String) {
        lock.withLock { problems[hostID] = .keyRejected }
    }

    static func clear(hostID: String) {
        lock.withLock { problems[hostID] = nil }
    }
}

/// Enforces the saved pin, including a requirement for explicit confirmation after Forget Host Key.
final class TOFUServerAuthenticationDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let hostID: String
    private let store: TOFUHostKeyStore

    init(hostID: String, store: TOFUHostKeyStore) {
        self.hostID = hostID
        self.store = store
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let decision = store.decision(hostID: hostID, publicKey: hostKey)
        SSHSignInRecord.hostKeyChecked(hostID: hostID, decision: decision)
        if decision == .trusted {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(SSHRemoteError.authenticationFailed)
        }
    }
}

/// Ensures any SSH-layer error (host key rejection, auth failure, protocol violation) actually
/// tears down the TCP connection.
///
/// `apple/swift-nio-ssh`'s own client example always pairs `NIOSSHHandler` with a handler like
/// this. Without it, a failed `NIOSSHClientServerAuthenticationDelegate` (TOFU mismatch) or
/// `NIOSSHClientUserAuthenticationDelegate` promise can leave the connection sitting open
/// indefinitely instead of closing — which previously meant a pending `createChannel` promise,
/// and therefore `exec()`, would hang forever. `NIOSSHClient.exec` also wraps channel setup in
/// an explicit deadline as a second, independent backstop against exactly that failure mode.
final class SSHConnectionErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Offers a single private key for public-key authentication and gives up if the server
/// doesn't advertise `publicKey` support (no password fallback is implemented).
final class SSHPrivateKeyAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let privateKey: NIOSSHPrivateKey
    /// Where a rejected key is recorded (`SSHSignInRecord`); nil records nothing.
    private let hostID: String?
    private var hasOffered = false

    init(username: String, privateKey: NIOSSHPrivateKey, hostID: String? = nil) {
        self.username = username
        self.privateKey = privateKey
        self.hostID = hostID
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !hasOffered, availableMethods.contains(.publicKey) else {
            // Out of offers: the host turned the key down (or takes no keys at all).
            if let hostID { SSHSignInRecord.keyRejected(hostID: hostID) }
            nextChallengePromise.succeed(nil)
            return
        }
        hasOffered = true
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "ssh-connection",
                offer: .privateKey(.init(privateKey: privateKey))
            )
        )
    }
}

/// Captures stdout/stderr and the exit status for a single SSH `exec` session channel.
///
/// `resultPromise` is only ever completed from inside `complete()`, guarded by nil-ing out
/// `resultPromise` first — that's deliberate: `EventLoopPromise.succeed`/`fail` trap if called
/// twice, so a caller wanting to force a timeout must go through `markTimedOut()` + closing the
/// channel (which drives `channelInactive`/`handlerRemoved` → `complete()`) rather than
/// completing the promise directly from outside.
final class ExecOutputHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let command: String
    private let lock = NSLock()
    private var resultPromise: EventLoopPromise<SSHExecResult>?
    private var stdout = Data()
    private var stderr = Data()
    private var exitCode: Int32?
    private var timedOut = false

    init(command: String, resultPromise: EventLoopPromise<SSHExecResult>) {
        self.command = command
        self.resultPromise = resultPromise
    }

    /// Must be called on this handler's event loop (i.e. from a callback scheduled on the
    /// parent SSH channel's event loop, which child channels share) before force-closing the
    /// channel, so the resulting completion reports a timeout instead of a bare `exitCode: -1`.
    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    /// Completes `resultPromise` if it is still pending. Safe to call more than once and from
    /// outside the pipeline — used when `createChannel` fails before this handler is installed,
    /// which would otherwise deallocate an incomplete `EventLoopPromise` and trap with
    /// "leaking promise".
    func failIfPending(_ error: Error) {
        lock.lock()
        let promise = resultPromise
        resultPromise = nil
        lock.unlock()
        promise?.fail(error)
    }

    func channelActive(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(request, promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let sshData = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = sshData.data else { return }
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        switch sshData.type {
        case .channel:
            stdout.append(contentsOf: bytes)
        case .stdErr:
            stderr.append(contentsOf: bytes)
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let status = event as? SSHChannelRequestEvent.ExitStatus {
            exitCode = Int32(status.exitStatus)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        complete()
    }

    private func complete() {
        lock.lock()
        let promise = resultPromise
        resultPromise = nil
        let timedOut = self.timedOut
        let exitCode = self.exitCode
        let stdout = self.stdout
        let stderr = self.stderr
        lock.unlock()

        guard let promise else { return }
        if timedOut {
            promise.fail(SSHRemoteError.commandFailed(exitCode: -1, stderr: "exec timed out"))
            return
        }
        guard let exitCode else {
            // The channel went away without ever reporting an exit status, and this wasn't the
            // deliberate timeout case above. Every host this app manages runs OpenSSH's `sshd`
            // (see `SSHRemoteError.tmuxMissing`'s Homebrew/apt install hint elsewhere in this
            // codebase — this isn't a generic SSH client aimed at arbitrary server
            // implementations), and a compliant OpenSSH server always sends exit-status before
            // closing the channel for a command that actually ran to completion. So a missing
            // exit code here is evidence the *connection* died (peer
            // RST/FIN, a Wi-Fi/cellular handoff, a network drop mid-command), not evidence the
            // command quietly succeeded. Synthesizing `exitCode: -1` for that case used to let
            // `SessionService` misreport it as a "command failed" alert for something that was
            // never a remote failure, and it silently skipped the pool's retry-once path (which
            // only ever sees a *thrown* error). Failing with `.unreachable` instead fixes both:
            // an honest, existing user-facing message, and a real error the pool can act on.
            //
            // (A command killed by a signal is reported over a distinct `ExitSignal` request
            // this handler doesn't track, not by omitting `ExitStatus` — and `exec` here is only
            // ever used for this app's own short, app-controlled management commands (tmux
            // new-session/list/kill, mkdir, test -d, ...), never an interactive user shell, so
            // that case is not a realistic concern for this path either way.)
            promise.fail(SSHRemoteError.unreachable)
            return
        }
        promise.succeed(
            SSHExecResult(
                exitCode: exitCode,
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self)
            )
        )
    }
}

/// Real `SSHExecuting` implementation backed by `apple/swift-nio-ssh`.
///
/// A thin adapter over `SSHConnectionPool`/`PooledSSHConnection`: the dial/auth/exec machinery
/// itself (including the error-mapping heuristic — failures before TCP is established map to
/// `.unreachable`; failures after TCP connects map to `.authenticationFailed`; a non-zero remote
/// exit code is not an error at this layer) now lives in `PooledSSHConnection`, which keeps one
/// authenticated connection open per host across many commands instead of dialing fresh for
/// every `exec`.
///
/// There is exactly **one** pool, shared by every `NIOSSHClient` instance, so a host that's both
/// reachability-probed (`ReachabilityProbe`) and running an active session (`SessionService` via
/// `SessionServiceFactory`) still holds a single parent SSH connection, not two. That's only
/// possible because the two timeouts that matter while *dialing* — `connectTimeoutSeconds` and
/// `handshakeDeadlineSeconds` — are fixed, app-level constants rather than something each
/// `NIOSSHClient` instance can override: if they were per-instance (as they used to be), whoever
/// dialed a given host first would silently decide those budgets for every other caller of that
/// same host too. The exec timeout doesn't have that problem, because it's a parameter of each
/// `exec(_:timeoutSeconds:)` call rather than baked into the connection at dial time (see
/// `PooledConnecting.exec`) — so it stays instance-configurable here without any
/// cross-contamination risk. `ReachabilityProbe` uses that to keep its own short exec timeout
/// while still sharing the one pooled connection, and layers its own overall deadline around the
/// whole call to get back the fast-fail behaviour the old per-instance connect/handshake timeouts
/// used to give it.
public struct NIOSSHClient: SSHExecuting {
    /// Fixed for every dial, regardless of which `NIOSSHClient` instance triggers it — see the
    /// type-level doc comment for why these two specifically cannot be per-instance.
    private static let connectTimeoutSeconds: Int64 = 10
    private static let handshakeDeadlineSeconds: Int64 = 15

    /// The single pool shared by every `NIOSSHClient` instance — see the type-level doc comment
    /// for why there must be exactly one. Also exposed as the default pool for
    /// `SSHTerminalSession`, so attaching a terminal to a host reuses the same authenticated
    /// connection as any `exec` (reachability probe, list/create/kill) against that host,
    /// instead of dialing its own.
    ///
    /// On the Mac, a host that is this Mac (`ThisMac`) gets a `LocalConnection`: its commands
    /// and terminals run locally, with no SSH at all.
    static let shared = SSHConnectionPool { config in
        #if os(macOS)
        if ThisMac.matches(config) { return LocalConnection() }
        #endif
        return try await PooledSSHConnection.dial(
            config,
            hostKeyStore: TOFUHostKeyStore(),
            connectTimeoutSeconds: connectTimeoutSeconds,
            handshakeDeadlineSeconds: handshakeDeadlineSeconds
        )
    }

    /// Bounds how long a remote command may run before it's forcibly killed. Safe to customize
    /// per instance/call — see the type-level doc comment.
    private let execTimeoutSeconds: Int64

    public init(execTimeoutSeconds: Int64 = 30) {
        self.execTimeoutSeconds = execTimeoutSeconds
    }

    public func exec(_ config: HostConnectionConfig, command: String) async throws -> SSHExecResult {
        try await Self.shared.exec(config, command: command, timeoutSeconds: execTimeoutSeconds)
    }
}
