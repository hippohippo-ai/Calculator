import Foundation
import CryptoKit
import CommonCrypto
import Security

enum VaultCryptoError: LocalizedError {
    case randomFailure
    case kdfFailure
    case sealFailed
    case malformedFile
    case authenticationFailed
    case missingSource(String)

    var errorDescription: String? {
        switch self {
        case .randomFailure:
            return "安全随机数生成失败。"
        case .kdfFailure:
            return "密钥派生失败。"
        case .sealFailed:
            return "加密失败。"
        case .malformedFile:
            return "加密文件格式无效或已损坏。"
        case .authenticationFailed:
            return "文件校验失败，可能已损坏或密钥不匹配。"
        case .missingSource(let name):
            return "找不到文件：\(name)"
        }
    }
}

/// All cryptographic primitives used by the vault.
///
/// - Password-derived key: PBKDF2-HMAC-SHA256 (stored iteration count, per-envelope salt).
/// - Vault master key: random 256-bit key wrapped with AES-GCM and kept in Keychain.
/// - Files: chunked AES-GCM (1 MiB chunks, sequential chunk index bound as AAD).
/// - Index / thumbnails / small values: single AES-GCM sealed boxes.
enum VaultCrypto {
    static let chunkSize = 1024 * 1024
    static let keyByteCount = 32
    private static let fileMagic = Data([0x56, 0x4C, 0x54, 0x31]) // "VLT1"
    private static let masterKeyWrapAAD = Data("Calculator.Vault.MasterKeyWrap.v1".utf8)
    private static let chunkAADPrefix = Data("Calculator.Vault.FileChunk.v1".utf8)
    private static let verifierKeyInfo = Data("Calculator.Vault.VerifierKey.v1".utf8)

    // MARK: - Randomness & key helpers

    static func randomBytes(count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, baseAddress)
        }
        guard status == errSecSuccess else {
            throw VaultCryptoError.randomFailure
        }
        return data
    }

    static func keyData(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) {
            difference |= left ^ right
        }
        return difference == 0
    }

    // MARK: - Password KDF and key wrapping

    static func derivePasswordKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passwordData = Data(password.utf8)
        guard !passwordData.isEmpty, !salt.isEmpty, iterations > 0 else {
            throw VaultCryptoError.kdfFailure
        }
        var derived = Data(count: keyByteCount)
        let status = derived.withUnsafeMutableBytes { derivedBytes -> Int32 in
            passwordData.withUnsafeBytes { passwordBytes -> Int32 in
                salt.withUnsafeBytes { saltBytes -> Int32 in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                        derivedBytes.count
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultCryptoError.kdfFailure
        }
        return SymmetricKey(data: derived)
    }

    static func makeVerifier(with derivedKey: SymmetricKey, salt: Data) -> Data {
        let material = Data(SHA256.hash(data: verifierKeyInfo + keyData(derivedKey)))
        let verifierKey = SymmetricKey(data: material)
        let code = HMAC<SHA256>.authenticationCode(for: salt, using: verifierKey)
        return Data(code)
    }

    static func wrapMasterKey(_ masterKey: SymmetricKey, using wrappingKey: SymmetricKey) throws -> Data {
        let plaintext = keyData(masterKey)
        let box = try AES.GCM.seal(plaintext, using: wrappingKey, authenticating: masterKeyWrapAAD)
        guard let combined = box.combined else {
            throw VaultCryptoError.sealFailed
        }
        return combined
    }

    static func unwrapMasterKey(_ wrapped: Data, using wrappingKey: SymmetricKey) throws -> SymmetricKey {
        let box = try AES.GCM.SealedBox(combined: wrapped)
        let plaintext = try AES.GCM.open(box, using: wrappingKey, authenticating: masterKeyWrapAAD)
        guard plaintext.count == keyByteCount else {
            throw VaultCryptoError.authenticationFailed
        }
        return SymmetricKey(data: plaintext)
    }

    // MARK: - Small sealed values

    static func seal(_ plaintext: Data, using key: SymmetricKey, authenticating aad: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = box.combined else {
            throw VaultCryptoError.sealFailed
        }
        return combined
    }

    static func open(_ sealed: Data, using key: SymmetricKey, authenticating aad: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: sealed)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    // MARK: - Chunked streaming file encryption

    /// Encrypts `sourceURL` to `destinationURL` as `"VLT1"` followed by
    /// `[UInt32 big-endian sealedLength][AES-GCM combined chunk]` records.
    static func encryptFile(at sourceURL: URL, to destinationURL: URL, using key: SymmetricKey) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
        do {
            let input = try FileHandle(forReadingFrom: sourceURL)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try output.write(contentsOf: fileMagic)
            var index: UInt64 = 0
            while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
                let sealed = try seal(chunk, using: key, authenticating: chunkAAD(index: index))
                guard sealed.count <= Int(UInt32.max) else {
                    throw VaultCryptoError.sealFailed
                }
                var length = UInt32(sealed.count).bigEndian
                let lengthData = withUnsafeBytes(of: &length) { Data($0) }
                try output.write(contentsOf: lengthData)
                try output.write(contentsOf: sealed)
                index += 1
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
        try SecureFileStore.setCompleteProtection(at: destinationURL)
    }

    static func decryptFile(at sourceURL: URL, to destinationURL: URL, using key: SymmetricKey) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
        do {
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try readChunks(from: sourceURL, using: key) { plaintext in
                try output.write(contentsOf: plaintext)
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
        try SecureFileStore.setCompleteProtection(at: destinationURL)
    }

    static func decryptToData(at sourceURL: URL, using key: SymmetricKey) throws -> Data {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        var result = Data()
        try readChunks(from: sourceURL, using: key) { plaintext in
            result.append(plaintext)
        }
        return result
    }

    // MARK: - Private

    private static func readChunks(
        from sourceURL: URL,
        using key: SymmetricKey,
        consume: (Data) throws -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        guard let magic = try readExactly(4, from: input), magic == fileMagic else {
            throw VaultCryptoError.malformedFile
        }
        let maximumSealedLength = chunkSize + 64
        var index: UInt64 = 0
        while true {
            guard let lengthData = try readExactly(4, from: input) else {
                break // Clean EOF between chunks.
            }
            guard lengthData.count == 4 else {
                throw VaultCryptoError.malformedFile
            }
            let length = lengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0, Int(length) <= maximumSealedLength else {
                throw VaultCryptoError.malformedFile
            }
            guard let sealed = try readExactly(Int(length), from: input), sealed.count == Int(length) else {
                throw VaultCryptoError.malformedFile
            }
            let plaintext: Data
            do {
                plaintext = try open(sealed, using: key, authenticating: chunkAAD(index: index))
            } catch {
                throw VaultCryptoError.authenticationFailed
            }
            guard plaintext.count <= chunkSize else {
                throw VaultCryptoError.malformedFile
            }
            try consume(plaintext)
            index += 1
        }
    }

    /// Returns exactly `count` bytes, `nil` only when zero bytes remain at a clean EOF.
    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let piece = try handle.read(upToCount: count - data.count) else {
                if data.isEmpty { return nil }
                throw VaultCryptoError.malformedFile
            }
            if piece.isEmpty {
                if data.isEmpty { return nil }
                throw VaultCryptoError.malformedFile
            }
            data.append(piece)
        }
        return data
    }

    private static func chunkAAD(index: UInt64) -> Data {
        var bigEndianIndex = index.bigEndian
        let indexData = withUnsafeBytes(of: &bigEndianIndex) { Data($0) }
        return chunkAADPrefix + indexData
    }
}
