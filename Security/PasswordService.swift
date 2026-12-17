import Foundation
import CryptoKit

enum PasswordPolicy {
    static let galleryMinLength = 4
    static let galleryMaxLength = 12
    static let exportMinLength = 4
    static let exportMaxLength = 128
    static let kdfIterations: UInt32 = 150_000

    /// Factory defaults only. Personal passwords must never be hard-coded.
    static let defaultGalleryPassword: String? = "0000"
    static let defaultExportPassword: String? = "0000"

    static func isValidGalleryPassword(_ password: String) -> Bool {
        guard password.count >= galleryMinLength, password.count <= galleryMaxLength else { return false }
        return password.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    static func isValidExportPassword(_ password: String) -> Bool {
        let scalars = password.unicodeScalars
        guard scalars.count >= exportMinLength, scalars.count <= exportMaxLength else { return false }
        return scalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.newlines.contains(scalar)
        }
    }
}

/// Envelope for the gallery unlock password. It stores no password and no plaintext master key:
/// only salt, iteration count, a verifier and the AES-GCM wrapped vault master key.
struct VaultKeyEnvelope: Codable, Equatable {
    var version: Int = 1
    var passwordSalt: Data
    var verifierSalt: Data
    var iterations: UInt32
    var verifier: Data
    var wrappedMasterKey: Data
    var isUsingDefaultPassword: Bool
}

enum PasswordServiceError: LocalizedError, Equatable {
    case incorrectPassword
    case invalidNewGalleryPassword
    case invalidNewExportPassword
    case newPasswordMatchesOld
    case notInitialized
    case keychainFailure(String)
    case cryptoFailure(String)

    var errorDescription: String? {
        switch self {
        case .incorrectPassword:
            return "原密码不正确。"
        case .invalidNewGalleryPassword:
            return "图库解锁密码必须为 4–12 位纯数字。"
        case .invalidNewExportPassword:
            return "导出密码长度必须为 4–128 位，且不能包含换行或控制字符。"
        case .newPasswordMatchesOld:
            return "新密码不能与原密码相同。"
        case .notInitialized:
            return "密码尚未初始化，请重新启动应用。"
        case .keychainFailure(let detail):
            return "无法安全保存密码材料：\(detail)"
        case .cryptoFailure(let detail):
            return "密码材料处理失败：\(detail)"
        }
    }
}

/// Keeps the two passwords fully isolated:
/// - Gallery unlock password → `VaultKeyEnvelope` in Keychain (wraps the vault master key).
/// - Export archive password → independent Keychain item, never used for vault unlock.
final class PasswordService {
    static let galleryEnvelopeAccount = "vault.gallery.envelope.v1"
    static let exportPasswordAccount = "vault.export.password.v1"

    // MARK: - Bootstrap

    /// Creates the initial gallery envelope (default password 0000) when none exists.
    /// Returns whether the gallery still uses the factory default password.
    @discardableResult
    func bootstrapGalleryIfNeeded() throws -> Bool {
        if let existing = try loadGalleryEnvelope() {
            return existing.isUsingDefaultPassword
        }
        guard let defaultPassword = PasswordPolicy.defaultGalleryPassword else {
            throw PasswordServiceError.notInitialized
        }
        let envelope = try makeEnvelope(password: defaultPassword, isUsingDefaultPassword: true)
        try saveGalleryEnvelope(envelope)
        return true
    }

    /// Creates the independent export password item (factory default) when none exists.
    func bootstrapExportPasswordIfNeeded() throws {
        if KeychainStore.data(for: Self.exportPasswordAccount) == nil {
            guard let defaultPassword = PasswordPolicy.defaultExportPassword else {
                throw PasswordServiceError.notInitialized
            }
            try saveExportPassword(defaultPassword)
        }
    }

    // MARK: - Gallery password

    /// Returns the unwrapped vault master key when the password is correct.
    /// Throws `.incorrectPassword` for any wrong candidate; callers must not expose the difference.
    func unlockGalleryMasterKey(with password: String) throws -> SymmetricKey {
        guard PasswordPolicy.isValidGalleryPassword(password) else {
            throw PasswordServiceError.incorrectPassword
        }
        guard let envelope = try loadGalleryEnvelope() else {
            throw PasswordServiceError.notInitialized
        }
        return try openMasterKey(envelope: envelope, password: password)
    }

    /// Re-wraps the existing master key under a new password. Vault files are not re-encrypted.
    func changeGalleryPassword(oldPassword: String, newPassword: String) throws {
        guard let envelope = try loadGalleryEnvelope() else {
            throw PasswordServiceError.notInitialized
        }
        guard PasswordPolicy.isValidGalleryPassword(newPassword) else {
            throw PasswordServiceError.invalidNewGalleryPassword
        }
        guard oldPassword != newPassword else {
            throw PasswordServiceError.newPasswordMatchesOld
        }
        let masterKey = try openMasterKey(envelope: envelope, password: oldPassword)
        let newEnvelope = try makeEnvelope(
            password: newPassword,
            isUsingDefaultPassword: false,
            existingMasterKey: masterKey
        )
        try saveGalleryEnvelope(newEnvelope)
    }

    /// Reads the non-secret hint stored with the envelope: true only while the factory
    /// default password is still in use.
    func isUsingGalleryDefaultPassword() -> Bool {
        (try? loadGalleryEnvelope())?.isUsingDefaultPassword ?? false
    }

    // MARK: - Export password (completely independent)

    func currentExportPassword() throws -> String {
        guard let data = KeychainStore.data(for: Self.exportPasswordAccount),
              let password = String(data: data, encoding: .utf8),
              PasswordPolicy.isValidExportPassword(password) else {
            throw PasswordServiceError.notInitialized
        }
        return password
    }

    func isUsingDefaultExportPassword() -> Bool {
        guard let data = KeychainStore.data(for: Self.exportPasswordAccount),
              let password = String(data: data, encoding: .utf8),
              let defaultPassword = PasswordPolicy.defaultExportPassword else {
            return false
        }
        return VaultCrypto.constantTimeEquals(Data(password.utf8), Data(defaultPassword.utf8))
    }

    /// Verifies only the export password. It has no effect on the gallery unlock password.
    func verifyExportPassword(_ password: String) throws -> Bool {
        guard PasswordPolicy.isValidExportPassword(password) else { return false }
        let current = try currentExportPassword()
        return VaultCrypto.constantTimeEquals(Data(password.utf8), Data(current.utf8))
    }

    /// Changes only the export password after verifying its own previous value.
    func changeExportPassword(oldPassword: String, newPassword: String) throws {
        guard PasswordPolicy.isValidExportPassword(newPassword) else {
            throw PasswordServiceError.invalidNewExportPassword
        }
        guard oldPassword != newPassword else {
            throw PasswordServiceError.newPasswordMatchesOld
        }
        let current = try currentExportPassword()
        guard VaultCrypto.constantTimeEquals(Data(oldPassword.utf8), Data(current.utf8)) else {
            throw PasswordServiceError.incorrectPassword
        }
        try saveExportPassword(newPassword)
    }

    // MARK: - Private

    private func loadGalleryEnvelope() throws -> VaultKeyEnvelope? {
        guard let data = KeychainStore.data(for: Self.galleryEnvelopeAccount) else { return nil }
        do {
            return try JSONDecoder().decode(VaultKeyEnvelope.self, from: data)
        } catch {
            throw PasswordServiceError.keychainFailure("图库密钥信封无法解析")
        }
    }

    private func saveGalleryEnvelope(_ envelope: VaultKeyEnvelope) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(envelope)
        } catch {
            throw PasswordServiceError.cryptoFailure("无法编码密钥信封")
        }
        do {
            try KeychainStore.setData(data, account: Self.galleryEnvelopeAccount)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
    }

    private func saveExportPassword(_ password: String) throws {
        do {
            try KeychainStore.setData(Data(password.utf8), account: Self.exportPasswordAccount)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
    }

    private func makeEnvelope(
        password: String,
        isUsingDefaultPassword: Bool,
        existingMasterKey: SymmetricKey? = nil
    ) throws -> VaultKeyEnvelope {
        let passwordSalt = try VaultCrypto.randomBytes(count: 32)
        let verifierSalt = try VaultCrypto.randomBytes(count: 32)
        let iterations = PasswordPolicy.kdfIterations
        let derivedKey: SymmetricKey
        do {
            derivedKey = try VaultCrypto.derivePasswordKey(password: password, salt: passwordSalt, iterations: iterations)
        } catch {
            throw PasswordServiceError.cryptoFailure(error.localizedDescription)
        }
        let masterKey = existingMasterKey ?? SymmetricKey(size: .bits256)
        let verifier = VaultCrypto.makeVerifier(with: derivedKey, salt: verifierSalt)
        let wrapped: Data
        do {
            wrapped = try VaultCrypto.wrapMasterKey(masterKey, using: derivedKey)
        } catch {
            throw PasswordServiceError.cryptoFailure(error.localizedDescription)
        }
        return VaultKeyEnvelope(
            version: 1,
            passwordSalt: passwordSalt,
            verifierSalt: verifierSalt,
            iterations: iterations,
            verifier: verifier,
            wrappedMasterKey: wrapped,
            isUsingDefaultPassword: isUsingDefaultPassword
        )
    }

    private func openMasterKey(envelope: VaultKeyEnvelope, password: String) throws -> SymmetricKey {
        let derivedKey: SymmetricKey
        do {
            derivedKey = try VaultCrypto.derivePasswordKey(
                password: password,
                salt: envelope.passwordSalt,
                iterations: envelope.iterations
            )
        } catch {
            throw PasswordServiceError.incorrectPassword
        }
        let candidateVerifier = VaultCrypto.makeVerifier(with: derivedKey, salt: envelope.verifierSalt)
        guard VaultCrypto.constantTimeEquals(candidateVerifier, envelope.verifier) else {
            throw PasswordServiceError.incorrectPassword
        }
        do {
            return try VaultCrypto.unwrapMasterKey(envelope.wrappedMasterKey, using: derivedKey)
        } catch {
            throw PasswordServiceError.cryptoFailure("主密钥无法解开")
        }
    }
}
