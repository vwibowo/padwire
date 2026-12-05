import CryptoKit
import Foundation
import Security

enum WirelessIdentityError: LocalizedError {
    case keychain(OSStatus)
    case certificate(String)

    var errorDescription: String? {
        switch self {
        case .keychain(let code):
            code == -60008
                ? "Unlock the Mac login Keychain, then generate a new code."
                : "PadWire could not access its Keychain identity (\(code))."
        case .certificate(let detail): "PadWire could not create its wireless identity: \(detail)"
        }
    }
}

enum WirelessKeychain {
    private static let service = "dev.local.padwire.wireless.v2"

    static func read(_ account: String) throws -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw WirelessIdentityError.keychain(status)
        }
        return data
    }

    static func write(_ account: String, data: Data) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         [kSecValueData: data] as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw WirelessIdentityError.keychain(updateStatus)
        }
        var addition = query
        addition[kSecValueData] = data
        let addStatus = SecItemAdd(addition as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw WirelessIdentityError.keychain(addStatus)
        }
    }

    static func delete(_ account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct WirelessIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let pin: Data
    let wasCreated: Bool

    static func loadOrCreate() throws -> WirelessIdentity {
        try loadOrCreate(recoverExisting: true, wasRegenerated: false)
    }

    private static func loadOrCreate(
        recoverExisting: Bool, wasRegenerated: Bool
    ) throws -> WirelessIdentity {
        let p12: Data
        let saved = try WirelessKeychain.read("mac.identity")
        if let saved {
            p12 = saved
        } else {
            p12 = try createPKCS12()
            try WirelessKeychain.write("mac.identity", data: p12)
        }
        var imported: CFArray?
        let status = SecPKCS12Import(
            p12 as CFData,
            [kSecImportExportPassphrase: "padwire"] as CFDictionary,
            &imported
        )
        if status != errSecSuccess, saved != nil, recoverExisting {
            WirelessKeychain.delete("mac.identity")
            let replacement = try createPKCS12()
            try WirelessKeychain.write("mac.identity", data: replacement)
            return try loadOrCreate(recoverExisting: false, wasRegenerated: true)
        }
        guard status == errSecSuccess,
              let entries = imported as? [[String: Any]],
              let rawIdentity = entries.first?[kSecImportItemIdentity as String],
              CFGetTypeID(rawIdentity as CFTypeRef) == SecIdentityGetTypeID() else {
            throw WirelessIdentityError.keychain(status)
        }
        let identity = rawIdentity as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
              let certificate,
              let publicKey = SecCertificateCopyKey(certificate),
              let publicBytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw WirelessIdentityError.certificate("missing certificate public key")
        }
        // Security exports an RSA public key as PKCS#1. Wrap it as the SPKI
        // format returned by Android's PublicKey.getEncoded().
        let rsaAlgorithm = Data([
            0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
            0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00
        ])
        let spki = der(0x30, rsaAlgorithm + der(0x03, Data([0]) + publicBytes))
        return WirelessIdentity(identity: identity,
                                pin: Data(SHA256.hash(data: spki)),
                                wasCreated: saved == nil || wasRegenerated)
    }

    private static func der(_ tag: UInt8, _ contents: Data) -> Data {
        let count = contents.count
        let length: Data
        if count < 128 {
            length = Data([UInt8(count)])
        } else if count < 256 {
            length = Data([0x81, UInt8(count)])
        } else {
            length = Data([0x82, UInt8(count >> 8), UInt8(count & 255)])
        }
        return Data([tag]) + length + contents
    }

    private static func createPKCS12() throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("padwire-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("key.pem")
        let certificate = directory.appendingPathComponent("cert.pem")
        let p12 = directory.appendingPathComponent("identity.p12")
        try runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path,
            "-out", certificate.path, "-days", "3650", "-subj", "/CN=PadWire"
        ])
        try runOpenSSL([
            "pkcs12", "-export", "-inkey", key.path, "-in", certificate.path,
            "-out", p12.path, "-passout", "pass:padwire"
        ])
        return try Data(contentsOf: p12)
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw WirelessIdentityError.certificate(
                String(decoding: errorData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}
