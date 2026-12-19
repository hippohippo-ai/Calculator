import Foundation
import CryptoKit

enum PasswordPolicy {
    /// New gallery unlock format: exactly six characters made of digits and operators.
    static let galleryLength = 6
    /// Legacy vault envelopes (version 1) used 4–12 ASCII digits.
    static let legacyGalleryMinLength = 4
    static let legacyGalleryMaxLength = 12
    static let exportMinLength = 4
    static let exportMaxLength = 128
    static let kdfIterations: UInt32 = 300_000

    /// Factory defaults only. Personal passwords must never be hard-coded.
    static let galleryOperators = ["+", "−", "×", "÷"]
    static let defaultGalleryPassword: String? = "000000"
    static let legacyDefaultGalleryPassword: String? = "0000"
    static let defaultExportPassword: String? = "0000"
    /// Shared rule text used by every export password validation message.
    static let exportPasswordRuleText = "4–128 位，只能包含英文字母、数字和英文符号（不能包含空格、中文、全角字符或控制字符）"

    /// Bounds of any key sequence the calculator may offer to the unlock handler.
    static let candidateMinLength = legacyGalleryMinLength
    static let candidateMaxLength = legacyGalleryMaxLength

    static func isAllowedGalleryCharacter(_ character: Character) -> Bool {
        switch character {
        case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "−", "×", "÷":
            return true
        default:
            return false
        }
    }

    /// New-format gallery password: exactly 6 characters, each a digit (0–9) or an
    /// operator (+ − × ÷), in any combination.
    static func isValidGalleryPassword(_ password: String) -> Bool {
        guard password.count == galleryLength else { return false }
        return password.allSatisfy(isAllowedGalleryCharacter)
    }

    /// Legacy gallery password: 4–12 ASCII digits. Only accepted while a version-1
    /// envelope still exists, so existing installs are never locked out.
    static func isValidLegacyGalleryPassword(_ password: String) -> Bool {
        let scalars = password.unicodeScalars
        guard (legacyGalleryMinLength...legacyGalleryMaxLength).contains(scalars.count) else { return false }
        return scalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    /// Filters raw text down to canonical gallery-password characters and caps its length.
    /// ASCII "-", "*" and "/" map to "−", "×" and "÷" so hardware keyboards and pasted
    /// text work the same as the on-screen operator keys. Full-width digits and symbols and
    /// common dash variants fold to the same canonical characters.
    static func normalizeGalleryInput(_ raw: String, maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        var result = ""
        result.reserveCapacity(maxLength)
        for character in raw {
            guard let normalized = canonicalGalleryCharacter(character) else { continue }
            if result.count >= maxLength { break }
            result.append(normalized)
        }
        return result
    }

    private static func canonicalGalleryCharacter(_ character: Character) -> Character? {
        switch character {
        case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "+":
            return character
        case "-", "−", "–", "—", "－":
            return "−"
        case "*", "×", "✕", "✖", "＊":
            return "×"
        case "/", "÷", "／":
            return "÷"
        case "＋":
            return "+"
        case "０": return "0"
        case "１": return "1"
        case "２": return "2"
        case "３": return "3"
        case "４": return "4"
        case "５": return "5"
        case "６": return "6"
        case "７": return "7"
        case "８": return "8"
        case "９": return "9"
        default:
            return nil
        }
    }

    /// Export passwords are typed into third-party unzip tools, and the ZIP AES writer
    /// rejects passwords longer than 128 bytes. Allowing only printable ASCII (no spaces)
    /// keeps one character equal to one byte so every extractor derives the same key.
    static func isValidExportPassword(_ password: String) -> Bool {
        let scalars = password.unicodeScalars
        guard scalars.count >= exportMinLength, scalars.count <= exportMaxLength else { return false }
        return scalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E
        }
    }
}

/// Envelope for the gallery unlock password. It stores no password and no plaintext master key:
/// only salt, iteration count, a verifier and the AES-GCM wrapped vault master key.
struct VaultKeyEnvelope: Codable, Equatable {
    /// 1 = legacy 4–12 digit password format, 2 = six-character digits/operators format.
    var version: Int = 1
    var passwordSalt: Data
    var verifierSalt: Data
    var iterations: UInt32
    var verifier: Data
    var wrappedMasterKey: Data
    var isUsingDefaultPassword: Bool
}

/// Result of matching a typed calculator sequence against the primary or decoy vault.
struct UnlockedVaultAccess {
    let profile: VaultProfile
    let masterKey: SymmetricKey
}

enum PasswordServiceError: LocalizedError, Equatable {
    case incorrectPassword
    case incorrectGalleryPassword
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
        case .incorrectGalleryPassword:
            return "图库解锁密码不正确。"
        case .invalidNewGalleryPassword:
            return "图库解锁密码必须为 6 位，由数字和运算符（+ − × ÷）组成。"
        case .invalidNewExportPassword:
            return "导出密码必须为 \(PasswordPolicy.exportPasswordRuleText)。"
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

    // MARK: - Bootstrap

    /// Creates the initial gallery envelope (default password 000000) when none exists.
    /// A legacy default envelope (0000) is transparently re-wrapped to 000000 without
    /// changing the vault master key. Returns whether the gallery still uses the factory
    /// default password.
    @discardableResult
    func bootstrapGalleryIfNeeded() throws -> Bool {
        if let existing = try loadGalleryEnvelope() {
            if existing.version < 2,
               existing.isUsingDefaultPassword,
               let defaultPassword = PasswordPolicy.defaultGalleryPassword,
               let legacyPassword = PasswordPolicy.legacyDefaultGalleryPassword,
               let legacyMasterKey = try? openMasterKey(envelope: existing, password: legacyPassword) {
                let migrated = try makeEnvelope(
                    password: defaultPassword,
                    isUsingDefaultPassword: true,
                    existingMasterKey: legacyMasterKey
                )
                try saveGalleryEnvelope(migrated)
                return true
            }
            return existing.isUsingDefaultPassword
        }
        guard let defaultPassword = PasswordPolicy.defaultGalleryPassword else {
            throw PasswordServiceError.notInitialized
        }
        let envelope = try makeEnvelope(password: defaultPassword, isUsingDefaultPassword: true)
        try saveGalleryEnvelope(envelope)
        return true
    }

    /// Creates the independent export password item (factory default) only when the
    /// Keychain confirms the item is missing. A transient read failure throws instead of
    /// overwriting a user-chosen export password with the factory default.
    func bootstrapExportPasswordIfNeeded(profile: VaultProfile = .primary) throws {
        let existing: Data?
        do {
            existing = try KeychainStore.dataIfPresent(for: profile.exportPasswordAccount)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
        if existing == nil {
            guard let defaultPassword = PasswordPolicy.defaultExportPassword else {
                throw PasswordServiceError.notInitialized
            }
            try saveExportPassword(defaultPassword, profile: profile)
        }
    }

    // MARK: - Gallery password

    /// Matches the typed sequence against the primary and decoy vaults. Both envelopes are
    /// evaluated before returning so a decoy password and a wrong password always run the
    /// same KDF work, and both use the same silent failure so the calculator never reveals
    /// which vault exists.
    func unlockAnyVault(with candidate: String) throws -> UnlockedVaultAccess {
        let primaryEnvelope = try loadEnvelope(account: VaultProfile.primary.envelopeAccount)
        // A damaged or temporarily unreadable decoy envelope must never lock the primary
        // vault; only an actually readable decoy contributes a candidate key.
        let decoyEnvelope: VaultKeyEnvelope?
        do {
            decoyEnvelope = try loadEnvelope(account: VaultProfile.decoy.envelopeAccount)
        } catch {
            decoyEnvelope = nil
        }

        // Always run two KDFs (real or dummy) so an observer cannot tell whether a decoy
        // vault exists from unlock timing.
        // Use the other envelope's iteration count for a dummy KDF so envelopes created
        // before or after an iteration bump still take the same total time.
        let primaryKey = evaluateEnvelope(
            primaryEnvelope,
            candidate: candidate,
            dummyIterations: decoyEnvelope?.iterations ?? PasswordPolicy.kdfIterations
        )
        let decoyKey = evaluateEnvelope(
            decoyEnvelope,
            candidate: candidate,
            dummyIterations: primaryEnvelope?.iterations ?? PasswordPolicy.kdfIterations
        )
        if let primaryKey = primaryKey {
            return UnlockedVaultAccess(profile: .primary, masterKey: primaryKey)
        }
        if let decoyKey = decoyKey {
            return UnlockedVaultAccess(profile: .decoy, masterKey: decoyKey)
        }
        throw PasswordServiceError.incorrectPassword
    }

    /// Checks the selected vault's unlock password without changing vault state or keys.
    func verifyGalleryPassword(_ password: String, profile: VaultProfile = .primary) -> Bool {
        do {
            guard let envelope = try loadEnvelope(account: profile.envelopeAccount),
                  isPasswordFormatValid(password, for: envelope) else { return false }
            _ = try openMasterKey(envelope: envelope, password: password)
            return true
        } catch {
            return false
        }
    }

    /// Re-wraps the existing master key under a new six-character password in the current
    /// format. Vault files are not re-encrypted. Old legacy passwords are still accepted as
    /// `oldPassword` so the envelope can be upgraded in place.
    func changeGalleryPassword(
        oldPassword: String,
        newPassword: String,
        profile: VaultProfile = .primary
    ) throws {
        guard PasswordPolicy.isValidGalleryPassword(newPassword) else {
            throw PasswordServiceError.invalidNewGalleryPassword
        }
        guard oldPassword != newPassword else {
            throw PasswordServiceError.newPasswordMatchesOld
        }
        // Verify the old password FIRST so nobody can probe the other vault's password
        // with an arbitrary oldPassword. The conflict check and envelope derivation run
        // for both outcomes so a conflict and a successful change do the same KDF work.
        guard let envelope = try loadEnvelope(account: profile.envelopeAccount) else {
            throw PasswordServiceError.notInitialized
        }
        guard isPasswordFormatValid(oldPassword, for: envelope) else {
            throw PasswordServiceError.incorrectPassword
        }
        let masterKey = try openMasterKey(envelope: envelope, password: oldPassword)
        let otherProfile: VaultProfile = profile == .primary ? .decoy : .primary
        let conflictsWithOtherProfile = verifyGalleryPassword(newPassword, profile: otherProfile)
        let newEnvelope = try makeEnvelope(
            password: newPassword,
            isUsingDefaultPassword: false,
            existingMasterKey: masterKey
        )
        if conflictsWithOtherProfile {
            // Identical message and work for both profiles: never reveal which vault
            // owns the conflicting credential.
            throw PasswordServiceError.cryptoFailure("该密码不可用，请更换其他数字与运算符组合。")
        }
        try saveEnvelope(newEnvelope, account: profile.envelopeAccount)
    }

    /// True while the selected vault's stored envelope still uses the legacy numeric format.
    func isUsingLegacyGalleryPasswordFormat(profile: VaultProfile = .primary) -> Bool {
        do {
            guard let envelope = try loadEnvelope(account: profile.envelopeAccount) else { return false }
            return envelope.version < 2
        } catch {
            return false
        }
    }

    /// Reads the non-secret hint stored with the envelope: true only while the factory
    /// default password is still in use.
    func isUsingGalleryDefaultPassword(profile: VaultProfile = .primary) -> Bool {
        (try? loadEnvelope(account: profile.envelopeAccount))?.isUsingDefaultPassword ?? false
    }

    // MARK: - Decoy vault

    /// Strict existence check: returns false only when the Keychain confirms there is no
    /// decoy envelope. A transient read failure throws instead of looking like "not configured".
    func decoyVaultExists() throws -> Bool {
        do {
            return try KeychainStore.dataIfPresent(for: VaultProfile.decoy.envelopeAccount) != nil
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
    }

    /// UI-facing status only. Every decision that writes or deletes uses the throwing
    /// decoyVaultExists() check instead.
    var hasDecoyVaultConfigured: Bool {
        (try? decoyVaultExists()) ?? false
    }

    /// Creates the independent decoy vault envelope after verifying the primary password.
    /// The decoy vault starts empty with its own random master key.
    func configureDecoyPassword(primaryPassword: String, decoyPassword: String) throws {
        guard verifyGalleryPassword(primaryPassword, profile: .primary) else {
            throw PasswordServiceError.incorrectPassword
        }
        guard PasswordPolicy.isValidGalleryPassword(decoyPassword) else {
            throw PasswordServiceError.invalidNewGalleryPassword
        }
        guard !verifyGalleryPassword(decoyPassword, profile: .primary) else {
            throw PasswordServiceError.cryptoFailure("诱饵密码不能与主图库解锁密码相同。")
        }
        // A transient Keychain failure must throw here, never fall through and overwrite an
        // existing decoy envelope (which would make the old decoy data unreadable forever).
        guard try !decoyVaultExists() else {
            throw PasswordServiceError.cryptoFailure("诱饵图库已存在，请先停用后再重新设置。")
        }
        let envelope = try makeEnvelope(password: decoyPassword, isUsingDefaultPassword: false)
        // Give the decoy vault its own export password item (factory default) so the
        // decoy can never see or overwrite the primary vault's export password.
        try bootstrapExportPasswordIfNeeded(profile: .decoy)
        do {
            try saveEnvelope(envelope, account: VaultProfile.decoy.envelopeAccount)
        } catch {
            KeychainStore.remove(account: VaultProfile.decoy.exportPasswordAccount)
            throw error
        }
    }

    /// Erases the entire decoy vault directory first, then its envelope and export
    /// password. Returns false and keeps the Keychain items when the directory cannot be
    /// removed, so a failed erase never leaves an orphaned directory nobody can open.
    @discardableResult
    func removeDecoyVault() -> Bool {
        let decoyPaths = VaultPaths(profile: .decoy)
        let fm = FileManager.default
        if fm.fileExists(atPath: decoyPaths.root.path) {
            do {
                try fm.removeItem(at: decoyPaths.root)
            } catch {
                return false
            }
        }
        let envelopeRemoved = KeychainStore.remove(account: VaultProfile.decoy.envelopeAccount)
        let exportPasswordRemoved = KeychainStore.remove(account: VaultProfile.decoy.exportPasswordAccount)
        return envelopeRemoved && exportPasswordRemoved
    }

    // MARK: - Export password (completely independent)

    func currentExportPassword(profile: VaultProfile = .primary) throws -> String {
        let data: Data?
        do {
            data = try KeychainStore.dataIfPresent(for: profile.exportPasswordAccount)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
        guard let data = data,
              let password = String(data: data, encoding: .utf8),
              PasswordPolicy.isValidExportPassword(password) else {
            throw PasswordServiceError.notInitialized
        }
        return password
    }

    /// True when an export password item exists but breaks the current character rules
    /// (for example, a legacy password with spaces, Chinese or full-width characters).
    func isStoredExportPasswordUnsupported(profile: VaultProfile = .primary) -> Bool {
        guard let data = try? KeychainStore.dataIfPresent(for: profile.exportPasswordAccount) else {
            return false
        }
        guard let password = String(data: data, encoding: .utf8) else { return true }
        return !PasswordPolicy.isValidExportPassword(password)
    }

    func isUsingDefaultExportPassword(profile: VaultProfile = .primary) -> Bool {
        guard let data = try? KeychainStore.dataIfPresent(for: profile.exportPasswordAccount),
              let password = String(data: data, encoding: .utf8),
              let defaultPassword = PasswordPolicy.defaultExportPassword else {
            return false
        }
        return VaultCrypto.constantTimeEquals(Data(password.utf8), Data(defaultPassword.utf8))
    }

    /// Changes only the export password. The change is authorized by the current vault's
    /// gallery unlock password (the previous export password is not requested). It has no
    /// effect on the gallery unlock password.
    func changeExportPassword(
        galleryPassword: String,
        newPassword: String,
        profile: VaultProfile = .primary
    ) throws {
        guard PasswordPolicy.isValidExportPassword(newPassword) else {
            throw PasswordServiceError.invalidNewExportPassword
        }
        guard verifyGalleryPassword(galleryPassword, profile: profile) else {
            throw PasswordServiceError.incorrectGalleryPassword
        }
        if let current = try? currentExportPassword(profile: profile),
           VaultCrypto.constantTimeEquals(Data(newPassword.utf8), Data(current.utf8)) {
            throw PasswordServiceError.newPasswordMatchesOld
        }
        try saveExportPassword(newPassword, profile: profile)
    }

    // MARK: - Private

    private func loadGalleryEnvelope() throws -> VaultKeyEnvelope? {
        try loadEnvelope(account: VaultProfile.primary.envelopeAccount)
    }

    private func saveGalleryEnvelope(_ envelope: VaultKeyEnvelope) throws {
        try saveEnvelope(envelope, account: VaultProfile.primary.envelopeAccount)
    }

    private func loadEnvelope(account: String) throws -> VaultKeyEnvelope? {
        let data: Data?
        do {
            data = try KeychainStore.dataIfPresent(for: account)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
        guard let data = data else { return nil }
        do {
            return try JSONDecoder().decode(VaultKeyEnvelope.self, from: data)
        } catch {
            throw PasswordServiceError.keychainFailure("图库密钥信封无法解析")
        }
    }

    private func saveEnvelope(_ envelope: VaultKeyEnvelope, account: String) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(envelope)
        } catch {
            throw PasswordServiceError.cryptoFailure("无法编码密钥信封")
        }
        do {
            try KeychainStore.setData(data, account: account)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
    }

    private func saveExportPassword(_ password: String, profile: VaultProfile) throws {
        do {
            try KeychainStore.setData(Data(password.utf8), account: profile.exportPasswordAccount)
        } catch {
            throw PasswordServiceError.keychainFailure(error.localizedDescription)
        }
    }

    private static let dummySalt = Data(repeating: 0x5A, count: 32)

    /// Opens the master key when the envelope exists and the candidate has the right
    /// format; otherwise spends the same PBKDF2 work against a dummy salt so unlock timing
    /// does not reveal whether a decoy vault is configured.
    private func evaluateEnvelope(
        _ envelope: VaultKeyEnvelope?,
        candidate: String,
        dummyIterations: UInt32
    ) -> SymmetricKey? {
        guard let envelope = envelope, isPasswordFormatValid(candidate, for: envelope) else {
            _ = try? VaultCrypto.derivePasswordKey(
                password: candidate,
                salt: Self.dummySalt,
                iterations: dummyIterations
            )
            return nil
        }
        return try? openMasterKey(envelope: envelope, password: candidate)
    }

    private func isPasswordFormatValid(_ password: String, for envelope: VaultKeyEnvelope) -> Bool {
        if envelope.version >= 2 {
            return PasswordPolicy.isValidGalleryPassword(password)
        }
        return PasswordPolicy.isValidLegacyGalleryPassword(password)
    }

    private func makeEnvelope(
        password: String,
        isUsingDefaultPassword: Bool,
        existingMasterKey: SymmetricKey? = nil,
        version: Int = 2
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
            version: version,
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
