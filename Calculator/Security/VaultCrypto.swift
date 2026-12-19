import Foundation
import CryptoKit
import CommonCrypto
import Security

enum VaultCryptoError: LocalizedError, Equatable {
    case randomFailure
    case kdfFailure
    case sealFailed
    case malformedFile
    case authenticationFailed
    case missingSource(String)
    case cancelled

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
        case .cancelled:
            return "操作已取消。"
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
    private static let fileMagicV1 = Data([0x56, 0x4C, 0x54, 0x31]) // "VLT1"
    private static let fileMagicV2 = Data([0x56, 0x4C, 0x54, 0x32]) // "VLT2"
    private static let fileIDByteCount = 16
    private static let masterKeyWrapAAD = Data("Calculator.Vault.MasterKeyWrap.v1".utf8)
    private static let chunkAADPrefixV1 = Data("Calculator.Vault.FileChunk.v1".utf8)
    private static let chunkAADPrefixV2 = Data("Calculator.Vault.FileChunk.v2".utf8)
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
        defer { derived.resetBytes(in: 0..<derived.count) }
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
        var plaintext = keyData(masterKey)
        defer { plaintext.resetBytes(in: 0..<plaintext.count) }
        let box = try AES.GCM.seal(plaintext, using: wrappingKey, authenticating: masterKeyWrapAAD)
        guard let combined = box.combined else {
            throw VaultCryptoError.sealFailed
        }
        return combined
    }

    static func unwrapMasterKey(_ wrapped: Data, using wrappingKey: SymmetricKey) throws -> SymmetricKey {
        let box = try AES.GCM.SealedBox(combined: wrapped)
        var plaintext = try AES.GCM.open(box, using: wrappingKey, authenticating: masterKeyWrapAAD)
        defer { plaintext.resetBytes(in: 0..<plaintext.count) }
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

    /// Encrypts sourceURL to destinationURL in the current VLT2 format:
    /// "VLT2" + random 16-byte file ID + [UInt32 big-endian sealedLength][AES-GCM combined]
    /// records. Each chunk's AAD binds the file ID, the chunk index and a final-chunk flag,
    /// so a truncated file or a chunk moved in from another file fails authentication.
    /// A zero-byte file still gets one empty final chunk so an empty file is not just a header.
    static func encryptFile(
        at sourceURL: URL,
        to destinationURL: URL,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
        do {
            let fileID = try randomBytes(count: fileIDByteCount)
            let input = try FileHandle(forReadingFrom: sourceURL)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try output.write(contentsOf: fileMagicV2)
            try output.write(contentsOf: fileID)

            var index: UInt64 = 0
            var pending = try input.read(upToCount: chunkSize) ?? Data()
            while true {
                if shouldCancel?() == true {
                    throw VaultCryptoError.cancelled
                }
                let next = try input.read(upToCount: chunkSize) ?? Data()
                let isFinal = next.isEmpty
                let sealed = try seal(
                    pending,
                    using: key,
                    authenticating: chunkAADV2(fileID: fileID, index: index, isFinal: isFinal)
                )
                guard sealed.count <= Int(UInt32.max) else {
                    throw VaultCryptoError.sealFailed
                }
                var length = UInt32(sealed.count).bigEndian
                let lengthData = withUnsafeBytes(of: &length) { Data($0) }
                try output.write(contentsOf: lengthData)
                try output.write(contentsOf: sealed)
                if isFinal { break }
                pending = next
                index += 1
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
        try SecureFileStore.setCompleteProtection(at: destinationURL)
    }

    /// Encrypts an in-memory payload straight to disk in VLT2 format, avoiding a temporary
    /// plaintext file on disk. Used when saving an edited photo that is already in memory.
    static func encryptData(_ data: Data, to destinationURL: URL, using key: SymmetricKey) throws {
        let fm = FileManager.default
        try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
        do {
            let fileID = try randomBytes(count: fileIDByteCount)
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try output.write(contentsOf: fileMagicV2)
            try output.write(contentsOf: fileID)

            let total = data.count
            var offset = 0
            var index: UInt64 = 0
            while true {
                let end = min(offset + chunkSize, total)
                let chunk = offset < end ? data.subdata(in: offset..<end) : Data()
                let isFinal = end >= total
                let sealed = try seal(
                    chunk,
                    using: key,
                    authenticating: chunkAADV2(fileID: fileID, index: index, isFinal: isFinal)
                )
                guard sealed.count <= Int(UInt32.max) else {
                    throw VaultCryptoError.sealFailed
                }
                var length = UInt32(sealed.count).bigEndian
                let lengthData = withUnsafeBytes(of: &length) { Data($0) }
                try output.write(contentsOf: lengthData)
                try output.write(contentsOf: sealed)
                if isFinal { break }
                offset = end
                index += 1
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
        try SecureFileStore.setCompleteProtection(at: destinationURL)
    }

    static func decryptFile(
        at sourceURL: URL,
        to destinationURL: URL,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
        do {
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try readChunks(from: sourceURL, using: key, shouldCancel: shouldCancel) { plaintext in
                try output.write(contentsOf: plaintext)
            }
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
        try SecureFileStore.setCompleteProtection(at: destinationURL)
    }

    static func decryptToData(
        at sourceURL: URL,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VaultCryptoError.missingSource(sourceURL.lastPathComponent)
        }
        var result = Data()
        try readChunks(from: sourceURL, using: key, shouldCancel: shouldCancel) { plaintext in
            result.append(plaintext)
        }
        return result
    }

    // MARK: - Private

    private static func readChunks(
        from sourceURL: URL,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil,
        consume: (Data) throws -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        guard let magic = try readExactly(4, from: input) else {
            throw VaultCryptoError.malformedFile
        }
        if magic == fileMagicV1 {
            try readChunksV1(from: input, using: key, shouldCancel: shouldCancel, consume: consume)
        } else if magic == fileMagicV2 {
            try readChunksV2(from: input, using: key, shouldCancel: shouldCancel, consume: consume)
        } else {
            throw VaultCryptoError.malformedFile
        }
    }

    /// Legacy VLT1 reader kept so vaults written by older builds keep opening.
    private static func readChunksV1(
        from input: FileHandle,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil,
        consume: (Data) throws -> Void
    ) throws {
        let maximumSealedLength = chunkSize + 64
        var index: UInt64 = 0
        while let lengthData = try readExactly(4, from: input) {
            if shouldCancel?() == true {
                throw VaultCryptoError.cancelled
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
                plaintext = try open(sealed, using: key, authenticating: chunkAADV1(index: index))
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

    /// VLT2 reader. Rejects truncation at a chunk boundary and any chunk that was moved in
    /// from another file or reordered, because every chunk authenticates the file ID, its
    /// own index and whether it is the final chunk.
    private static func readChunksV2(
        from input: FileHandle,
        using key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil,
        consume: (Data) throws -> Void
    ) throws {
        guard let rawFileID = try readExactly(fileIDByteCount, from: input),
              rawFileID.count == fileIDByteCount else {
            throw VaultCryptoError.malformedFile
        }
        let fileID = rawFileID
        let maximumSealedLength = chunkSize + 64
        var index: UInt64 = 0
        var sawFinal = false
        while let lengthData = try readExactly(4, from: input) {
            if shouldCancel?() == true {
                throw VaultCryptoError.cancelled
            }
            guard !sawFinal else {
                // Extra data after the authenticated final chunk is not a valid VLT2 file.
                throw VaultCryptoError.malformedFile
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
            if let plaintext = try? open(
                sealed,
                using: key,
                authenticating: chunkAADV2(fileID: fileID, index: index, isFinal: false)
            ) {
                guard plaintext.count <= chunkSize else {
                    throw VaultCryptoError.malformedFile
                }
                if !plaintext.isEmpty {
                    try consume(plaintext)
                }
            } else if let plaintext = try? open(
                sealed,
                using: key,
                authenticating: chunkAADV2(fileID: fileID, index: index, isFinal: true)
            ) {
                guard plaintext.count <= chunkSize else {
                    throw VaultCryptoError.malformedFile
                }
                sawFinal = true
                if !plaintext.isEmpty {
                    try consume(plaintext)
                }
            } else {
                throw VaultCryptoError.authenticationFailed
            }
            index += 1
        }
        // A clean EOF before any authenticated final chunk means the file was truncated.
        guard sawFinal else {
            throw VaultCryptoError.authenticationFailed
        }
    }

    /// Returns exactly count bytes, nil only when zero bytes remain at a clean EOF.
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

    private static func chunkAADV1(index: UInt64) -> Data {
        var bigEndianIndex = index.bigEndian
        let indexData = withUnsafeBytes(of: &bigEndianIndex) { Data($0) }
        return chunkAADPrefixV1 + indexData
    }

    private static func chunkAADV2(fileID: Data, index: UInt64, isFinal: Bool) -> Data {
        var bigEndianIndex = index.bigEndian
        let finalFlag: UInt8 = isFinal ? 1 : 0
        var aad = Data()
        aad.reserveCapacity(chunkAADPrefixV2.count + fileID.count + 8 + 1)
        aad.append(chunkAADPrefixV2)
        aad.append(fileID)
        aad.append(withUnsafeBytes(of: &bigEndianIndex) { Data($0) })
        aad.append(finalFlag)
        return aad
    }
}
