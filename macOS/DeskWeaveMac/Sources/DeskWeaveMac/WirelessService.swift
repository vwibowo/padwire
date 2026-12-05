import Foundation
import Darwin
import Network
import Security

private enum WirelessWire {
    static let pairPort: NWEndpoint.Port = 5902
    static let videoPort: NWEndpoint.Port = 5903
    static let macConfirmation = Data("PadWire Mac confirmation v1".utf8)
    static let tabletConfirmation = Data("PadWire Tablet confirmation v1".utf8)
    static let sessionLabel = Data("PadWire session v1".utf8)
    static let pairingKeyLabel = Data("PadWire pairing payload v1".utf8)
}

private final class ReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

private struct WirelessSocket {
    let connection: NWConnection

    func waitUntilReady(on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ReadyGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume() }
                case .failed(let error):
                    if gate.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if gate.claim() { continuation.resume(throwing: PairError.exchangeFailed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func read(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let remaining = count - result.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
                    data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: PairError.invalidMessage) }
                    if complete { /* A short chunk is handled by the next read. */ }
                }
            }
            result.append(chunk)
        }
        return result
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}

@MainActor
final class WirelessService {
    var onCodeChanged: ((String?, Date?) -> Void)?
    var onAuthenticated: ((NWConnection, String) -> Void)?
    var onStatus: ((String) -> Void)?

    private let queue = DispatchQueue(label: "padwire.wireless", qos: .userInitiated)
    private var pairingListener: NWListener?
    private var videoListener: NWListener?
    private var identity: WirelessIdentity?
    private var code: String?
    private var codeExpiresAt: Date?
    private var expiryTask: Task<Void, Never>?
    private var failedAttempts = 0
    private var stopped = false
    private var identityLoading = false
    private var pairingRequested = false
    let macID: String

    init() {
        if let saved = UserDefaults.standard.string(forKey: "PadWire.macID") {
            macID = saved
        } else {
            macID = UUID().uuidString.lowercased()
            UserDefaults.standard.set(macID, forKey: "PadWire.macID")
        }
    }

    func start() {
        guard !identityLoading, identity == nil else { return }
        stopped = false
        identityLoading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let identity = try WirelessIdentity.loadOrCreate()
                await self?.startListeners(identity: identity)
            } catch {
                await self?.reportStartupError(error)
            }
        }
    }

    private func reportStartupError(_ error: Error) {
        identityLoading = false
        guard !stopped else { return }
        fputs("PadWire wireless startup: \(error)\n", stderr)
        onStatus?("Wi-Fi unavailable: \(error.localizedDescription)")
    }

    private func startListeners(identity: WirelessIdentity) {
        identityLoading = false
        guard !stopped else { return }
        do {
            self.identity = identity
            if identity.wasCreated,
               UserDefaults.standard.string(forKey: "PadWire.pairedTabletID") != nil {
                UserDefaults.standard.removeObject(forKey: "PadWire.pairedTabletID")
                onStatus?("Wi-Fi identity was renewed. Pair the tablet again.")
            }
            let tls = NWProtocolTLS.Options()
            guard let secureIdentity = sec_identity_create(identity.identity) else {
                throw PairError.exchangeFailed
            }
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secureIdentity)
            let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: WirelessWire.videoPort)
            listener.service = NWListener.Service(
                name: "PadWire-\(macID)", type: "_padwire._tcp"
            )
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in await self?.handleVideo(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    Task { @MainActor [weak self] in
                        self?.onStatus?("Wi-Fi service failed: \(error.localizedDescription)")
                    }
                }
            }
            listener.start(queue: queue)
            videoListener = listener
            if pairingRequested {
                pairingRequested = false
                beginPairing()
            }
        } catch {
            reportStartupError(error)
        }
    }

    func beginPairing() {
        guard identity != nil else {
            pairingRequested = true
            start()
            onStatus?("Waiting for PadWire's Mac Keychain identity…")
            return
        }
        stopPairing()
        do {
            code = try makeCode()
            codeExpiresAt = Date().addingTimeInterval(120)
            failedAttempts = 0
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: WirelessWire.pairPort)
            listener.service = NWListener.Service(
                name: "PadWire-\(macID)", type: "_padwire-pair._tcp"
            )
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in await self?.handlePairing(connection) }
            }
            listener.start(queue: queue)
            pairingListener = listener
            onCodeChanged?(code, codeExpiresAt)
            let issuedCode = code
            expiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled, let self,
                      self.code == issuedCode else { return }
                self.stopPairing()
                self.onStatus?("Pairing code expired. Generate a new code.")
            }
        } catch {
            onStatus?("Cannot start pairing: \(error.localizedDescription)")
        }
    }

    func stopPairing() {
        expiryTask?.cancel()
        expiryTask = nil
        pairingListener?.cancel()
        pairingListener = nil
        code = nil
        codeExpiresAt = nil
        onCodeChanged?(nil, nil)
    }

    func stop() {
        stopped = true
        pairingRequested = false
        stopPairing()
        videoListener?.cancel()
        videoListener = nil
    }

    func forgetPairing() {
        if let saved = UserDefaults.standard.string(forKey: "PadWire.pairedTabletID") {
            WirelessKeychain.delete("tablet.\(saved)")
        }
        UserDefaults.standard.removeObject(forKey: "PadWire.pairedTabletID")
        onStatus?("Wi-Fi pairing removed.")
    }

    var hasPairing: Bool {
        UserDefaults.standard.string(forKey: "PadWire.pairedTabletID") != nil
    }

    var localAddress: String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return "Unavailable" }
        defer { freeifaddrs(head) }
        var choices: [(String, String)] = []
        var current = head
        while let interface = current {
            let value = interface.pointee
            if let address = value.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET),
               value.ifa_flags & UInt32(IFF_UP) != 0,
               value.ifa_flags & UInt32(IFF_LOOPBACK) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let size = socklen_t(address.pointee.sa_len)
                if getnameinfo(address, size, &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    choices.append((String(cString: value.ifa_name), String(cString: host)))
                }
            }
            current = value.ifa_next
        }
        return choices.first(where: { $0.0 == "en0" })?.1
            ?? choices.first(where: { $0.0.hasPrefix("en") })?.1
            ?? choices.first?.1 ?? "Unavailable"
    }

    private func handlePairing(_ connection: NWConnection) async {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { connection.cancel() }
        }
        defer { timeout.cancel() }
        let socket = WirelessSocket(connection: connection)
        do {
            guard let code, let expires = codeExpiresAt,
                  Date() < expires, failedAttempts < 3,
                  let pin = identity?.pin else { throw PairError.expired }
            try await socket.waitUntilReady(on: queue)
            let request = try await socket.read(68)
            guard let tabletID = String(data: request.prefix(36), encoding: .utf8),
                  UUID(uuidString: tabletID) != nil else { throw PairError.invalidMessage }
            let tabletMessage = request.suffix(32)
            let session = try SpakeSession(macRole: true, code: code,
                                           macID: macID, tabletID: tabletID)
            let macMessage = try session.message()
            let shared = try session.finish(peerMessage: tabletMessage)
            let transcript = Data(macID.utf8) + Data(tabletID.utf8)
                + macMessage + tabletMessage
            let macProof = try PairCrypto.hmac(
                key: shared, message: WirelessWire.macConfirmation + transcript
            )
            try await socket.send(macMessage + macProof)
            let tabletProof = try await socket.read(32)
            let expected = try PairCrypto.hmac(
                key: shared, message: WirelessWire.tabletConfirmation + transcript
            )
            guard PairCrypto.constantTimeEqual(tabletProof, expected) else {
                throw PairError.authenticationFailed
            }
            guard self.code == code, Date() < expires,
                  failedAttempts < 3 else { throw PairError.expired }
            let credential = try PairCrypto.random(count: 32)
            let pairingKey = try PairCrypto.hmac(
                key: shared, message: WirelessWire.pairingKeyLabel
            )
            let plaintext = credential + pin + Data(macID.utf8)
            let sealed = try PairCrypto.sealed(plaintext, key: pairingKey)
            try await socket.send(sealed)
            guard self.code == code else { throw PairError.expired }
            try WirelessKeychain.write("tablet.\(tabletID)", data: credential)
            if let oldID = UserDefaults.standard.string(forKey: "PadWire.pairedTabletID"),
               oldID != tabletID {
                WirelessKeychain.delete("tablet.\(oldID)")
            }
            UserDefaults.standard.set(tabletID, forKey: "PadWire.pairedTabletID")
            stopPairing()
            onStatus?("Tablet paired over Wi-Fi.")
        } catch {
            failedAttempts += 1
            if failedAttempts >= 3 || (codeExpiresAt.map { Date() >= $0 } ?? true) {
                stopPairing()
            }
            onStatus?("Pairing failed: \(error.localizedDescription)")
        }
        connection.cancel()
    }

    private func handleVideo(_ connection: NWConnection) async {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { connection.cancel() }
        }
        defer { timeout.cancel() }
        let socket = WirelessSocket(connection: connection)
        do {
            try await socket.waitUntilReady(on: queue)
            let nonce = try PairCrypto.random(count: 32)
            try await socket.send(nonce)
            let response = try await socket.read(68)
            guard let tabletID = String(data: response.prefix(36), encoding: .utf8),
                  tabletID == UserDefaults.standard.string(forKey: "PadWire.pairedTabletID"),
                  let credential = try WirelessKeychain.read("tablet.\(tabletID)") else {
                throw PairError.authenticationFailed
            }
            let expected = try PairCrypto.hmac(
                key: credential,
                message: WirelessWire.sessionLabel + nonce + Data(tabletID.utf8)
                    + Data(macID.utf8)
            )
            guard PairCrypto.constantTimeEqual(response.suffix(32), expected) else {
                throw PairError.authenticationFailed
            }
            onAuthenticated?(connection, tabletID)
            return
        } catch {
            onStatus?("Wi-Fi connection rejected: \(error.localizedDescription)")
            connection.cancel()
        }
    }

    private func makeCode() throws -> String {
        let limit = UInt32.max - UInt32.max % 100_000_000
        var value: UInt32 = 0
        repeat {
            let bytes = try PairCrypto.random(count: 4)
            value = bytes.withUnsafeBytes { $0.load(as: UInt32.self) }
        } while value >= limit
        return String(format: "%08d", value % 100_000_000)
    }
}
