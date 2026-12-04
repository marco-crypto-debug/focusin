import CommonCrypto
import Foundation

/// 管理員密碼雜湊工具（PBKDF2-HMAC-SHA256）。
///
/// 舊版使用「單輪 SHA-256 + 16-byte salt」，對 4 碼數字密碼可在毫秒內暴力破解。
/// 本工具改用 PBKDF2-HMAC-SHA256（預設 210,000 次迭代），並提供舊格式驗證與
/// 登入成功後自動升級（rehash）的能力。
///
/// 儲存格式（單一字串，salt 內嵌，不再需要獨立的 salt key）：
/// `pbkdf2-sha256$<iterations>$<saltHex>$<derivedKeyHex>`
enum PasswordHasher {
    /// 迭代次數：210,000 次（OWASP 2023 對 PBKDF2-HMAC-SHA256 的建議下限）。
    static let defaultIterations: UInt32 = 210_000
    static let saltLength = 16
    static let keyLength = 32

    /// 產生新的雜湊字串。
    static func makeHash(_ password: String, iterations: UInt32 = defaultIterations) -> String {
        let salt = Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max) })
        let derived = pbkdf2(password: password, salt: salt, iterations: iterations)
        return "pbkdf2-sha256$\(iterations)$\(salt.hexString)$\(derived.hexString)"
    }

    /// 驗證密碼是否符合儲存的雜湊字串（僅支援新格式）。
    static func verify(_ password: String, storedHash: String) -> Bool {
        let parts = storedHash.split(separator: "$", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "pbkdf2-sha256",
              let iterations = UInt32(parts[1]),
              iterations > 0 else {
            return false
        }
        let salt = Data(hex: String(parts[2]))
        let expected = Data(hex: String(parts[3]))
        guard !salt.isEmpty, !expected.isEmpty else { return false }
        let derived = pbkdf2(password: password, salt: salt, iterations: iterations)
        return constantTimeEquals(derived, expected)
    }

    /// 是否為新格式（用於判斷是否需要從舊 SHA-256 升級）。
    static func isModernHash(_ storedHash: String) -> Bool {
        storedHash.hasPrefix("pbkdf2-sha256$")
    }

    /// 舊格式驗證：`SHA256(salt + password)`，salt 由呼叫端另行提供。
    /// 僅用於一次性遷移，成功後應立即以 `makeHash` 覆寫。
    static func verifyLegacySHA256(_ password: String, salt: Data, storedHex: String) -> Bool {
        let digest = SHA256Digest.hash(salt + Data(password.utf8))
        return constantTimeEquals(digest, Data(hex: storedHex))
    }

    // MARK: - 內部

    private static func pbkdf2(password: String, salt: Data, iterations: UInt32) -> Data {
        let passwordBytes = Array(password.utf8)
        var derived = Data(count: keyLength)
        let status = derived.withUnsafeMutableBytes { derivedPtr -> Int32 in
            guard let derivedBase = derivedPtr.bindMemory(to: UInt8.self).baseAddress else {
                return Int32(kCCParamError)
            }
            return salt.withUnsafeBytes { saltPtr -> Int32 in
                guard let saltBase = saltPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(kCCParamError)
                }
                return passwordBytes.withUnsafeBufferPointer { pwPtr -> Int32 in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) },
                        passwordBytes.count,
                        saltBase,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBase,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { return Data() }
        return derived
    }

    /// 常數時間比較，避免時序側通道。
    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }
}

/// 供舊格式遷移使用的 SHA-256 包裝（避免在 Shared 內直接依賴 CryptoKit 的呼叫點散落）。
enum SHA256Digest {
    static func hash(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }
}

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0 else {
            self = Data()
            return
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            guard let next = trimmed.index(index, offsetBy: 2, limitedBy: trimmed.endIndex),
                  let byte = UInt8(trimmed[index..<next], radix: 16) else {
                self = Data()
                return
            }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}
