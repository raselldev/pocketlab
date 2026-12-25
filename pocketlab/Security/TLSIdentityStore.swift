import Foundation
import Security

/// Stores a PKCS#12 bundle (certificate + private key) in the Keychain for TLS termination.
nonisolated final class TLSIdentityStore: @unchecked Sendable {
    enum ImportError: Error, CustomStringConvertible {
        case wrongPassword
        case invalid(OSStatus)
        case noIdentity

        var description: String {
            switch self {
            case .wrongPassword: return "Wrong password for the .p12 file"
            case .invalid(let status): return "Could not read the .p12 file (OSStatus \(status))"
            case .noIdentity: return "The .p12 file does not contain a certificate with a private key"
            }
        }
    }

    nonisolated struct Summary: Sendable, Equatable {
        var subject: String
    }

    private let keychain: KeychainStore
    private let lock = NSLock()
    private var cached: SecIdentity?

    init(keychain: KeychainStore = KeychainStore(service: "dev.pocketlab.tls")) {
        self.keychain = keychain
    }

    /// Validates and stores a .p12 file. Returns the certificate subject.
    @discardableResult
    func importPKCS12(_ data: Data, password: String) throws -> Summary {
        let identity = try Self.identity(from: data, password: password)
        keychain.set(data, for: "p12")
        keychain.setString(password, for: "password")
        lock.withLock { cached = identity }
        return Self.summary(identity)
    }

    func remove() {
        keychain.delete("p12")
        keychain.delete("password")
        lock.withLock { cached = nil }
    }

    var identity: SecIdentity? {
        lock.withLock {
            if let cached { return cached }
            guard let data = keychain.get("p12"), let password = keychain.getString("password"),
                  let identity = try? Self.identity(from: data, password: password) else { return nil }
            cached = identity
            return identity
        }
    }

    var summary: Summary? { identity.map(Self.summary) }

    private static func identity(from data: Data, password: String) throws -> SecIdentity {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        if status == errSecAuthFailed { throw ImportError.wrongPassword }
        guard status == errSecSuccess else { throw ImportError.invalid(status) }
        guard let array = items as? [[String: Any]], let first = array.first,
              let value = first[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else { throw ImportError.noIdentity }
        // Safe: the CFTypeID check above guarantees this is a SecIdentity.
        return value as! SecIdentity
    }

    private static func summary(_ identity: SecIdentity) -> Summary {
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        let subject = certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Unknown certificate"
        return Summary(subject: subject)
    }
}
