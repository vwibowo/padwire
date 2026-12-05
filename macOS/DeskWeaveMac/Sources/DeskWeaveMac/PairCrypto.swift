import Foundation
import PadWireCrypto
import Security

enum PairError: LocalizedError {
    case invalidCode
    case exchangeFailed
    case authenticationFailed
    case invalidMessage
    case expired

    var errorDescription: String? {
        switch self {
        case .invalidCode: "Enter the eight-digit code shown on the Mac."
        case .exchangeFailed: "Secure pairing could not be completed."
        case .authenticationFailed: "The pairing code does not match."
        case .invalidMessage: "The other device sent an invalid pairing message."
        case .expired: "The pairing code has expired. Generate a new code."
        }
    }
}

final class SpakeSession {
    private var state: OpaquePointer?

    init(macRole: Bool, code: String, macID: String, tabletID: String) throws {
        guard let state = code.withCString({ codePointer in
            macID.withCString { macPointer in
                tabletID.withCString { tabletPointer in
                    pw_spake_new(macRole ? 1 : 0, codePointer, macPointer, tabletPointer)
                }
            }
        }) else { throw PairError.invalidCode }
        self.state = state
    }

    deinit { if let state { pw_spake_free(state) } }

    func message() throws -> Data {
        guard let state else { throw PairError.exchangeFailed }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard pw_spake_message(state, &bytes) == 1 else { throw PairError.exchangeFailed }
        return Data(bytes)
    }

    func finish(peerMessage: Data) throws -> Data {
        guard let state, peerMessage.count == 32 else { throw PairError.invalidMessage }
        var key = [UInt8](repeating: 0, count: 64)
        let succeeded = peerMessage.withUnsafeBytes { buffer in
            pw_spake_finish(state, buffer.bindMemory(to: UInt8.self).baseAddress, &key)
        }
        guard succeeded == 1 else { throw PairError.exchangeFailed }
        return Data(key)
    }
}

enum PairCrypto {
    static func hmac(key: Data, message: Data) throws -> Data {
        var digest = [UInt8](repeating: 0, count: 32)
        let succeeded = key.withUnsafeBytes { keyBytes in
            message.withUnsafeBytes { messageBytes in
                pw_hmac(keyBytes.bindMemory(to: UInt8.self).baseAddress, key.count,
                        messageBytes.bindMemory(to: UInt8.self).baseAddress, message.count,
                        &digest)
            }
        }
        guard succeeded == 1 else { throw PairError.exchangeFailed }
        return Data(digest)
    }

    static func sealed(_ plaintext: Data, key: Data) throws -> Data {
        let nonce = try random(count: 12)
        var encrypted = [UInt8](repeating: 0, count: plaintext.count + 16)
        var encryptedCount = 0
        let succeeded = key.withUnsafeBytes { keyBytes in
            nonce.withUnsafeBytes { nonceBytes in
                plaintext.withUnsafeBytes { plainBytes in
                    pw_seal(keyBytes.bindMemory(to: UInt8.self).baseAddress,
                            nonceBytes.bindMemory(to: UInt8.self).baseAddress,
                            plainBytes.bindMemory(to: UInt8.self).baseAddress,
                            plaintext.count, &encrypted, &encryptedCount)
                }
            }
        }
        guard succeeded == 1 else { throw PairError.exchangeFailed }
        return nonce + Data(encrypted.prefix(encryptedCount))
    }

    static func random(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw PairError.exchangeFailed
        }
        return Data(bytes)
    }

    static func constantTimeEqual(_ first: Data, _ second: Data) -> Bool {
        guard first.count == second.count else { return false }
        return zip(first, second).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
