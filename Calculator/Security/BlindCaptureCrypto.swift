import Foundation
import CryptoKit

/// Public-key sealing for camera captures made while the vault is locked.
///
/// The primary vault owns a Curve25519 key pair. The public key stays readable while
/// locked and seals captures as .bvlt files; the private key is wrapped by the primary
/// master key and stored in Keychain. The next primary unlock unwraps it and imports the
/// sealed captures through the normal recovery pipeline.
enum BlindCaptureCrypto {
    static let sealedExtension = "bvlt"
    private static let magic = Data([0x42, 0x56, 0x4C, 0x54])
    private static let publicKeyAccount = "vault.blind.pubkey.v1"
    private static let wrappedPrivateKeyAccount = "vault.blind.privkey.wrapped.v1"
    private static let privateKeyWrapAAD = Data("Calculator.Vault.BlindPrivKey.v1".utf8)
    private static let sharedInfo = Data("Calculator.Vault.BlindCapture.v1".utf8)

    /// Creates the blind-capture key pair when missing. Called only on a primary unlock.
    static func ensureKeyPair(masterKey: SymmetricKey) throws {
        let existingPublic = try KeychainStore.dataIfPresent(for: publicKeyAccount)
        let existingPrivate = try KeychainStore.dataIfPresent(for: wrappedPrivateKeyAccount)
        if existingPublic != nil, existingPrivate != nil {
            return
        }
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKeyData = privateKey.publicKey.rawRepresentation
        var rawPrivate = privateKey.rawRepresentation
        defer { rawPrivate.resetBytes(in: 0..<rawPrivate.count) }
        let wrappedPrivate = try VaultCrypto.seal(rawPrivate, using: masterKey, authenticating: privateKeyWrapAAD)
        // Write the wrapped private key first: a crash between writes leaves no public key,
        // so no capture can have been sealed to a key pair without its private half.
        try KeychainStore.setData(wrappedPrivate, account: wrappedPrivateKeyAccount)
        try KeychainStore.setData(publicKeyData, account: publicKeyAccount)
    }

    /// Seals a plaintext capture into destinationURL (BVLT magic + 32-byte ephemeral public
    /// key + VLT2 body) using an ephemeral X25519 key and HKDF-SHA256.
    static func sealFile(at sourceURL: URL, to destinationURL: URL) throws {
        guard let publicKeyData = try KeychainStore.dataIfPresent(for: publicKeyAccount) else {
            throw VaultCryptoError.missingSource("BlindCapturePublicKey")
        }
        let recipientPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyData)
        let ephemeralPrivate = Curve25519.KeyAgreement.PrivateKey()
        let ephemeralPublicData = ephemeralPrivate.publicKey.rawRepresentation
        let sharedSecret = try ephemeralPrivate.sharedSecretFromKeyAgreement(with: recipientPublicKey)
        let fileKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: ephemeralPublicData,
            sharedInfo: sharedInfo,
            outputByteCount: 32
        )

        let fm = FileManager.default
        let tempVLT = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).vlt.tmp")
        defer { try? fm.removeItem(at: tempVLT) }
        try VaultCrypto.encryptFile(at: sourceURL, to: tempVLT, using: fileKey)
        do {
            try SecureFileStore.createProtectedEmptyFile(at: destinationURL)
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }
            try output.write(contentsOf: magic)
            try output.write(contentsOf: ephemeralPublicData)
            let input = try FileHandle(forReadingFrom: tempVLT)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try SecureFileStore.setCompleteProtection(at: destinationURL)
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    /// Seals sourceURL into <source>.bvlt and removes the plaintext source on success.
    /// Returns false and leaves the plaintext source untouched on any failure.
    static func sealAndRemoveOriginal(at sourceURL: URL) -> Bool {
        let destinationURL = URL(fileURLWithPath: sourceURL.path + "." + sealedExtension)
        do {
            try sealFile(at: sourceURL, to: destinationURL)
            try FileManager.default.removeItem(at: sourceURL)
            return true
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            return false
        }
    }

    /// Reproduces the plaintext file at destinationURL from a .bvlt file using masterKey.
    static func unsealFile(
        at sourceURL: URL,
        to destinationURL: URL,
        masterKey: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil
    ) throws {
        if shouldCancel?() == true {
            throw VaultCryptoError.cancelled
        }
        guard let wrappedPrivate = try KeychainStore.dataIfPresent(for: wrappedPrivateKeyAccount) else {
            throw VaultCryptoError.authenticationFailed
        }
        var rawPrivate = try VaultCrypto.open(wrappedPrivate, using: masterKey, authenticating: privateKeyWrapAAD)
        defer { rawPrivate.resetBytes(in: 0..<rawPrivate.count) }
        let recipientPrivate = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivate)

        let fm = FileManager.default
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        guard let headerMagic = try input.read(upToCount: magic.count), headerMagic == magic,
              let ephemeralPublicData = try input.read(upToCount: 32), ephemeralPublicData.count == 32 else {
            throw VaultCryptoError.malformedFile
        }
        let ephemeralPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralPublicData)
        let sharedSecret = try recipientPrivate.sharedSecretFromKeyAgreement(with: ephemeralPublic)
        let fileKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: ephemeralPublicData,
            sharedInfo: sharedInfo,
            outputByteCount: 32
        )

        let tempVLT = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).vlt.tmp")
        defer { try? fm.removeItem(at: tempVLT) }
        try SecureFileStore.createProtectedEmptyFile(at: tempVLT)
        do {
            let vltOut = try FileHandle(forWritingTo: tempVLT)
            defer { try? vltOut.close() }
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                if shouldCancel?() == true {
                    throw VaultCryptoError.cancelled
                }
                try vltOut.write(contentsOf: chunk)
            }
        }
        do {
            try VaultCrypto.decryptFile(
                at: tempVLT,
                to: destinationURL,
                using: fileKey,
                shouldCancel: shouldCancel
            )
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }
}
