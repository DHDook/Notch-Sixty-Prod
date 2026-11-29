import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

// E16 S5 (behind `e16.local-api`): the self-signed P-256 certificate the LAN listener serves. The DER is written here
// (no dependency): an X.509 v3 certificate signed with ECDSA and SHA-256 (RFC 5280, RFC 5758). It is made the first time
// "Allow devices on this network" is turned on, kept in the Keychain (key and certificate) and reused, so its SHA-256
// fingerprint, which a client pins, stays the same across launches. Nothing here is on the audio path.

enum LocalAPIDER {
    static func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        var bytes: [UInt8] = []
        var rest = count
        while rest > 0 { bytes.insert(UInt8(rest & 0xFF), at: 0); rest >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] { [tag] + length(content.count) + content }
    static func sequence(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
    static func set(_ content: [UInt8]) -> [UInt8] { tlv(0x31, content) }
    static func oid(_ bytes: [UInt8]) -> [UInt8] { tlv(0x06, bytes) }
    static func utf8(_ text: String) -> [UInt8] { tlv(0x0C, Array(text.utf8)) }
    static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x03, [0x00] + bytes) }
    static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x04, bytes) }
    static let boolTrue: [UInt8] = [0x01, 0x01, 0xFF]

    /// A non-negative INTEGER from big-endian magnitude bytes (leading zeros trimmed, a zero byte added if the top bit is set).
    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, bytes)
    }

    static func utcTime(_ date: Date) -> [UInt8] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let text = String(
            format: "%02d%02d%02d%02d%02d%02dZ", (parts.year ?? 2000) % 100, parts.month ?? 1, parts.day ?? 1,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        return tlv(0x17, Array(text.utf8))
    }

    // Object identifiers (RFC 5480, RFC 5758, RFC 5280).
    static let ecdsaWithSHA256 = oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
    static let ecPublicKey = oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
    static let prime256v1 = oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
    static let commonName = oid([0x55, 0x04, 0x03])
    static let basicConstraints = oid([0x55, 0x1D, 0x13])
    static let keyUsage = oid([0x55, 0x1D, 0x0F])
    static let extendedKeyUsage = oid([0x55, 0x1D, 0x25])
    static let serverAuth = oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])
}

/// The key and certificate kept between launches.
struct LocalAPICertificateMaterial: Codable, Equatable, Sendable {
    /// ANSI X9.63 private key (04 || X || Y || K), 97 bytes.
    var privateKey: Data
    var certificate: Data

    /// Lower-case hex SHA-256 of the DER certificate; this is what a client pins.
    var fingerprint: String { Self.fingerprint(of: certificate) }

    static func fingerprint(of certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    /// `AB:CD:...` for reading aloud or comparing by eye.
    var fingerprintDisplay: String {
        let hex = fingerprint.uppercased()
        return stride(from: 0, to: hex.count, by: 2).map {
            let start = hex.index(hex.startIndex, offsetBy: $0)
            return String(hex[start..<hex.index(start, offsetBy: 2)])
        }.joined(separator: ":")
    }
}

enum LocalAPICertificateBuilder {
    static let commonName = "Notch Sixty Local API"
    static let validityYears = 10

    /// Builds a certificate for `key`, valid from a day before `now` for ten years.
    static func make(key: P256.Signing.PrivateKey, now: Date, serial: [UInt8]) -> Data {
        let name = LocalAPIDER.sequence(LocalAPIDER.set(LocalAPIDER.sequence(LocalAPIDER.commonName, LocalAPIDER.utf8(commonName))))
        let notBefore = now.addingTimeInterval(-86_400)
        let notAfter = Calendar(identifier: .gregorian).date(byAdding: .year, value: validityYears, to: now) ?? now
        let spki = LocalAPIDER.sequence(
            LocalAPIDER.sequence(LocalAPIDER.ecPublicKey, LocalAPIDER.prime256v1),
            LocalAPIDER.bitString(Array(key.publicKey.x963Representation)))
        let extensions = LocalAPIDER.tlv(0xA3, LocalAPIDER.sequence(
            // basicConstraints: critical, CA false (empty SEQUENCE).
            LocalAPIDER.sequence(
                LocalAPIDER.basicConstraints, LocalAPIDER.boolTrue, LocalAPIDER.octetString(LocalAPIDER.sequence())),
            // keyUsage: critical, digitalSignature (bit 0).
            LocalAPIDER.sequence(
                LocalAPIDER.keyUsage, LocalAPIDER.boolTrue, LocalAPIDER.octetString([0x03, 0x02, 0x07, 0x80])),
            // extendedKeyUsage: serverAuth.
            LocalAPIDER.sequence(
                LocalAPIDER.extendedKeyUsage, LocalAPIDER.octetString(LocalAPIDER.sequence(LocalAPIDER.serverAuth)))))
        let tbs = LocalAPIDER.sequence(
            LocalAPIDER.tlv(0xA0, LocalAPIDER.integer([2])),
            LocalAPIDER.integer(serial),
            LocalAPIDER.sequence(LocalAPIDER.ecdsaWithSHA256),
            name,
            LocalAPIDER.sequence(LocalAPIDER.utcTime(notBefore), LocalAPIDER.utcTime(notAfter)),
            name,
            spki,
            extensions)
        let signature = (try? key.signature(for: Data(tbs)).derRepresentation) ?? Data()
        let certificate = LocalAPIDER.sequence(
            tbs, LocalAPIDER.sequence(LocalAPIDER.ecdsaWithSHA256), LocalAPIDER.bitString(Array(signature)))
        return Data(certificate)
    }
}

protocol LocalAPICertificateStore: AnyObject {
    func load() -> LocalAPICertificateMaterial?
    func save(_ material: LocalAPICertificateMaterial) -> Bool
}

final class InMemoryLocalAPICertificateStore: LocalAPICertificateStore {
    private(set) var material: LocalAPICertificateMaterial?
    var failSaves = false
    func load() -> LocalAPICertificateMaterial? { material }
    func save(_ material: LocalAPICertificateMaterial) -> Bool {
        guard !failSaves else { return false }
        self.material = material
        return true
    }
}

/// The app's Keychain: one generic-password item holding the key and certificate.
final class KeychainLocalAPICertificateStore: LocalAPICertificateStore {
    private let service: String
    private let account = "local-api-certificate"

    init(service: String = "com.notchsixty.local-api") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func load() -> LocalAPICertificateMaterial? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(LocalAPICertificateMaterial.self, from: data)
    }

    func save(_ material: LocalAPICertificateMaterial) -> Bool {
        guard let data = try? JSONEncoder().encode(material) else { return false }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// Loads the stored certificate or makes one the first time, and turns it into a TLS identity for the listener.
@MainActor
final class LocalAPICertificateManager {
    enum Failure: Error, Equatable {
        case notSaved
        case identityUnavailable(OSStatus)
        var message: String {
            switch self {
            case .notSaved: return "The certificate could not be saved to the Keychain."
            case .identityUnavailable(let status): return "The certificate could not be loaded for TLS (Keychain status \(status))."
            }
        }
    }

    private let store: LocalAPICertificateStore
    private let clock: ControlClock
    private let randomSerial: () -> [UInt8]

    init(
        store: LocalAPICertificateStore, clock: ControlClock = SystemControlClock(),
        randomSerial: @escaping () -> [UInt8] = LocalAPICertificateManager.secureSerial
    ) {
        self.store = store
        self.clock = clock
        self.randomSerial = randomSerial
    }

    nonisolated static func secureSerial() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        }
        bytes[0] &= 0x7F
        if bytes[0] == 0 { bytes[0] = 1 }
        return bytes
    }

    /// The stored material, made and saved on first use.
    func material() -> Result<LocalAPICertificateMaterial, Failure> {
        if let stored = store.load(), SecCertificateCreateWithData(nil, stored.certificate as CFData) != nil,
           (try? P256.Signing.PrivateKey(x963Representation: stored.privateKey)) != nil {
            return .success(stored)
        }
        let key = P256.Signing.PrivateKey()
        let made = LocalAPICertificateMaterial(
            privateKey: key.x963Representation,
            certificate: LocalAPICertificateBuilder.make(key: key, now: clock.now, serial: randomSerial()))
        guard store.save(made) else { return .failure(.notSaved) }
        return .success(made)
    }

    /// A TLS identity for the listener, made in memory: the key and certificate go into a PKCS#12 blob (made here) that
    /// `SecPKCS12Import` reads with `kSecImportToMemoryOnly`, so nothing extra is written to the Keychain and it works in
    /// the sandbox and in an unsigned test host.
    func identity(for material: LocalAPICertificateMaterial) -> Result<sec_identity_t, Failure> {
        guard let key = try? P256.Signing.PrivateKey(x963Representation: material.privateKey) else {
            return .failure(.identityUnavailable(errSecParam))
        }
        let password = "n60"
        let blob = LocalAPIPKCS12.make(
            certificate: material.certificate, pkcs8Key: key.derRepresentation, password: password,
            salt: Array(SHA256.hash(data: material.certificate).prefix(8)))
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: password, kSecImportToMemoryOnly as String: true]
        let status = SecPKCS12Import(blob as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let entry = (items as? [[String: Any]])?.first,
              let raw = entry[kSecImportItemIdentity as String]
        else { return .failure(.identityUnavailable(status == errSecSuccess ? errSecItemNotFound : status)) }
        // swiftlint:disable:next force_cast
        guard let secIdentity = sec_identity_create(raw as! SecIdentity) else {
            return .failure(.identityUnavailable(errSecItemNotFound))
        }
        return .success(secIdentity)
    }
}

/// A minimal PKCS#12 writer (RFC 7292): one shrouded key bag (PBES2, PBKDF2-HMAC-SHA-256 and AES-256-CBC, RFC 8018) and one certificate bag, integrity by HMAC-SHA-256 with
/// the PKCS#12 key derivation (appendix B). It exists only to hand a key and certificate to `SecPKCS12Import` in memory.
enum LocalAPIPKCS12 {
    private static func oid(_ tail: [UInt8]) -> [UInt8] { LocalAPIDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D] + tail) }
    private static var dataOID: [UInt8] { oid([0x01, 0x07, 0x01]) }
    private static var shroudedKeyBagOID: [UInt8] { oid([0x01, 0x0C, 0x0A, 0x01, 0x02]) }
    private static var certBagOID: [UInt8] { oid([0x01, 0x0C, 0x0A, 0x01, 0x03]) }
    private static var x509CertOID: [UInt8] { oid([0x01, 0x09, 0x16, 0x01]) }
    private static var localKeyIDOID: [UInt8] { oid([0x01, 0x09, 0x15]) }
    private static var sha256OID: [UInt8] { LocalAPIDER.oid([0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]) }
    static let iterations = 2048

    /// RFC 7292 B.2 with SHA-256 (u = 32, v = 64), producing 32 bytes for the MAC key (id 3).
    static func macKey(password: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        let v = 64
        var bmp: [UInt8] = []
        for unit in password.utf16 { bmp += [UInt8(unit >> 8), UInt8(unit & 0xFF)] }
        bmp += [0, 0]
        func stretch(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let count = v * ((bytes.count + v - 1) / v)
            return (0..<count).map { bytes[$0 % bytes.count] }
        }
        let input = stretch(salt) + stretch(bmp)
        var digest = Array(SHA256.hash(data: Data([UInt8](repeating: 3, count: v) + input)))
        for _ in 1..<iterations { digest = Array(SHA256.hash(data: Data(digest))) }
        return digest
    }

    private static var pbes2OID: [UInt8] { LocalAPIDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]) }
    private static var pbkdf2OID: [UInt8] { LocalAPIDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]) }
    private static var hmacSHA256OID: [UInt8] { LocalAPIDER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]) }
    private static var aes256CBCOID: [UInt8] { LocalAPIDER.oid([0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]) }

    /// EncryptedPrivateKeyInfo (RFC 5958) for `pkcs8`, encrypted with PBES2. The IV comes from the certificate-derived
    /// salt; the key is local and short-lived (the blob never leaves memory), so this is for the importer, not secrecy.
    static func shroud(_ pkcs8: Data, password: String, salt: [UInt8]) -> [UInt8] {
        let rounds = 2048
        let iv = Array(SHA256.hash(data: Data(salt + [0x49, 0x56])).prefix(16))
        var derived = [UInt8](repeating: 0, count: 32)
        let pw = Array(password.utf8)
        _ = pw.withUnsafeBufferPointer { passwordBytes in
            passwordBytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pw.count) { chars in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), chars, pw.count, salt, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &derived, derived.count)
            }
        }
        var output = [UInt8](repeating: 0, count: pkcs8.count + 16)
        var written = 0
        let plain = Array(pkcs8)
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
            derived, derived.count, iv, plain, plain.count, &output, output.count, &written)
        guard status == kCCSuccess else { return [] }
        let parameters = LocalAPIDER.sequence(
            LocalAPIDER.sequence(
                pbkdf2OID,
                LocalAPIDER.sequence(
                    LocalAPIDER.octetString(salt), LocalAPIDER.integer([UInt8(rounds >> 8), UInt8(rounds & 0xFF)]),
                    LocalAPIDER.sequence(hmacSHA256OID, [0x05, 0x00]))),
            LocalAPIDER.sequence(aes256CBCOID, LocalAPIDER.octetString(iv)))
        return LocalAPIDER.sequence(
            LocalAPIDER.sequence(pbes2OID, parameters), LocalAPIDER.octetString(Array(output.prefix(written))))
    }

    static func make(certificate: Data, pkcs8Key: Data, password: String, salt: [UInt8]) -> Data {
        let localKeyID: [UInt8] = [1, 0, 0, 0]
        let attributes = LocalAPIDER.set(LocalAPIDER.sequence(
            localKeyIDOID, LocalAPIDER.set(LocalAPIDER.octetString(localKeyID))))
        let certBag = LocalAPIDER.sequence(
            certBagOID,
            LocalAPIDER.tlv(0xA0, LocalAPIDER.sequence(x509CertOID, LocalAPIDER.tlv(0xA0, LocalAPIDER.octetString(Array(certificate))))),
            attributes)
        let keyBag = LocalAPIDER.sequence(
            shroudedKeyBagOID, LocalAPIDER.tlv(0xA0, shroud(pkcs8Key, password: password, salt: salt)), attributes)
        let safeContents = LocalAPIDER.sequence(certBag, keyBag)
        let authSafe = LocalAPIDER.sequence(LocalAPIDER.sequence(dataOID, LocalAPIDER.tlv(0xA0, LocalAPIDER.octetString(safeContents))))
        let key = SymmetricKey(data: macKey(password: password, salt: salt, iterations: iterations))
        let mac = Array(HMAC<SHA256>.authenticationCode(for: Data(authSafe), using: key))
        let macData = LocalAPIDER.sequence(
            LocalAPIDER.sequence(LocalAPIDER.sequence(sha256OID, [0x05, 0x00]), LocalAPIDER.octetString(mac)),
            LocalAPIDER.octetString(salt),
            LocalAPIDER.integer([UInt8(iterations >> 8), UInt8(iterations & 0xFF)]))
        return Data(LocalAPIDER.sequence(
            LocalAPIDER.integer([3]),
            LocalAPIDER.sequence(dataOID, LocalAPIDER.tlv(0xA0, LocalAPIDER.octetString(authSafe))),
            macData))
    }
}

/// The QR text for pairing: host, port, code and the certificate fingerprint a client pins.
enum LocalAPIPairingLink {
    static func text(host: String, port: UInt16, code: String, fingerprint: String) -> String {
        "notchsixty-pair://\(host):\(port)/?code=\(code)&fp=\(fingerprint)"
    }
}
