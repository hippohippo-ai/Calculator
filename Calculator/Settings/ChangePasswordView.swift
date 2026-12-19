import SwiftUI
import UIKit

enum PasswordChangeKind: Equatable {
    case gallery
    case export

    var navigationTitle: String {
        switch self {
        case .gallery: return "修改图库解锁密码"
        case .export: return "修改导出密码"
        }
    }

    /// First field: the original gallery unlock password for `.gallery`; the current
    /// gallery unlock password (not the old export password) for `.export`.
    var authPasswordTitle: String {
        switch self {
        case .gallery: return "原图库解锁密码"
        case .export: return "图库解锁密码"
        }
    }

    var newPasswordTitle: String {
        switch self {
        case .gallery: return "新图库解锁密码（6 位数字或运算符）"
        case .export: return "新导出密码（4–128 位，英文、数字、符号）"
        }
    }

    var confirmPasswordTitle: String {
        switch self {
        case .gallery: return "再次输入新图库解锁密码"
        case .export: return "再次输入新导出密码"
        }
    }

    var authPlaceholder: String {
        switch self {
        case .gallery: return "输入原解锁密码"
        case .export: return "输入当前图库解锁密码（数字或 + − × ÷）"
        }
    }

    var newPlaceholder: String {
        switch self {
        case .gallery: return "输入 6 位新密码（数字或 + − × ÷）"
        case .export: return "输入 4–128 位新密码（英文、数字、符号）"
        }
    }

    var confirmPlaceholder: String {
        switch self {
        case .gallery: return "再次输入 6 位新密码"
        case .export: return "再次输入新密码"
        }
    }
}

/// Password change form. `.gallery` verifies the original unlock password; `.export`
/// verifies the current gallery unlock password instead of the old export password.
/// Only the selected password type's Keychain material is written.
struct ChangePasswordView: View {
    let kind: PasswordChangeKind

    @EnvironmentObject private var appModel: AppModel
    @State private var authPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var isSubmitting = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case auth
        case new
        case confirm
    }

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(AppTheme.accent)
                        .padding(.top, 1)
                    Text(infoText)
                        .font(.system(size: 12))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                passwordField(
                    title: kind.authPasswordTitle,
                    placeholder: kind.authPlaceholder,
                    text: $authPassword,
                    field: .auth,
                    submitLabel: .next
                )
                passwordField(
                    title: kind.newPasswordTitle,
                    placeholder: kind.newPlaceholder,
                    text: $newPassword,
                    field: .new,
                    submitLabel: .next
                )
                passwordField(
                    title: kind.confirmPasswordTitle,
                    placeholder: kind.confirmPlaceholder,
                    text: $confirmPassword,
                    field: .confirm,
                    submitLabel: .done
                )
            } header: {
                Text(kind == .export ? "验证图库解锁密码并修改" : "验证并修改")
            } footer: {
                Text(footerText)
            }

            Section {
                Button {
                    submit()
                } label: {
                    HStack {
                        Spacer()
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("确认修改")
                            .font(.system(size: 15, weight: .semibold))
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
                .disabled(!canSubmit || isSubmitting)

                if let errorMessage = errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(AppTheme.danger)
                            .padding(.top, 1)
                        Text(errorMessage)
                            .font(.system(size: 13))
                            .foregroundColor(AppTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let successMessage = successMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(AppTheme.success)
                            .padding(.top, 1)
                        Text(successMessage)
                            .font(.system(size: 13))
                            .foregroundColor(AppTheme.success)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(kind.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                // Operator keys are offered for gallery password fields: every field for
                // `.gallery`, and only the unlock-password field for `.export`.
                if kind == .gallery || focusedField == .auth {
                    ForEach(PasswordPolicy.galleryOperators, id: \.self) { symbol in
                        Button(symbol) {
                            insertGallerySymbol(symbol)
                        }
                        .accessibilityLabel(operatorAccessibilityLabel(symbol))
                    }
                }
                Spacer()
                Button("完成") {
                    focusedField = nil
                }
            }
        }
    }

    private var infoText: String {
        switch kind {
        case .gallery:
            if appModel.isDefaultGalleryPassword {
                return "当前图库解锁密码仍为默认密码 000000。请先在“原图库解锁密码”中输入 000000，再设置只有你知道的新密码。新密码必须为 6 位，由数字 0–9 和运算符 + − × ÷ 组合而成；在计算器输入后长按 = 解锁。"
            }
            if appModel.isLegacyGalleryPassword {
                return "当前图库使用旧版纯数字解锁密码（4–12 位），仍可正常解锁。验证原密码后，请将新密码设置为 6 位数字与运算符（+ − × ÷）组合。此操作只更换图库解锁密码，不会重新加密图库文件，也不会影响导出密码。"
            }
            return "修改前必须验证原图库解锁密码。新密码必须为 6 位，由数字 0–9 和运算符 + − × ÷ 组合而成；在计算器输入后长按 = 解锁。此操作只更换图库解锁密码，不会重新加密图库文件，也不会影响导出密码。"
        case .export:
            let rule = "新密码必须为 \(PasswordPolicy.exportPasswordRuleText)。"
            if appModel.isDefaultExportPassword {
                return "当前导出密码仍为初始默认值 0000。修改导出密码前，请先验证当前图库解锁密码（不是原导出密码）。\(rule)"
            }
            return "修改前必须验证当前图库解锁密码（不是原导出密码）。\(rule)导出密码只用于 .zip / .7z 导出加密，不会影响已导出的压缩包。"
        }
    }

    private var footerText: String {
        switch kind {
        case .gallery:
            return "密码不会以明文保存在任何偏好设置中：钥匙串只保存加盐派生校验值与包裹后的图库主密钥。"
        case .export:
            return "导出密码独立保存在钥匙串的独立条目中，仅用于生成加密压缩包；修改时验证的是当前图库解锁密码。"
        }
    }

    private var canSubmit: Bool {
        !authPassword.isEmpty && !newPassword.isEmpty && !confirmPassword.isEmpty && newPassword == confirmPassword
    }

    @ViewBuilder
    private func passwordField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        field: Field,
        submitLabel: SubmitLabel
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
            SecureField(placeholder, text: text)
                .font(.system(size: 16))
                .focused($focusedField, equals: field)
                .submitLabel(submitLabel)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboardType(for: field))
                .onSubmit {
                    advanceFocus(from: field)
                }
                .onChange(of: text.wrappedValue) { _, newValue in
                    let filtered = filteredInput(newValue, for: field)
                    if filtered != newValue {
                        text.wrappedValue = filtered
                    }
                    errorMessage = nil
                    successMessage = nil
                }
        }
        .padding(.vertical, 3)
    }

    private func keyboardType(for field: Field) -> UIKeyboardType {
        switch kind {
        case .gallery:
            return .numberPad
        case .export:
            return field == .auth ? .numberPad : .default
        }
    }

    /// Fields that accept the gallery password alphabet (digits and + − × ÷).
    private func isGalleryInputField(_ field: Field) -> Bool {
        kind == .gallery || field == .auth
    }

    private func filteredInput(_ raw: String, for field: Field) -> String {
        if isGalleryInputField(field) {
            let limit = field == .auth ? PasswordPolicy.legacyGalleryMaxLength : PasswordPolicy.galleryLength
            return PasswordPolicy.normalizeGalleryInput(raw, maxLength: limit)
        }
        if raw.count > PasswordPolicy.exportMaxLength {
            return String(raw.prefix(PasswordPolicy.exportMaxLength))
        }
        return raw
    }

    private func insertGallerySymbol(_ symbol: String) {
        switch focusedField {
        case .auth:
            authPassword = PasswordPolicy.normalizeGalleryInput(
                authPassword + symbol,
                maxLength: PasswordPolicy.legacyGalleryMaxLength
            )
        case .new:
            guard isGalleryInputField(.new) else { return }
            newPassword = PasswordPolicy.normalizeGalleryInput(
                newPassword + symbol,
                maxLength: PasswordPolicy.galleryLength
            )
        case .confirm:
            guard isGalleryInputField(.confirm) else { return }
            confirmPassword = PasswordPolicy.normalizeGalleryInput(
                confirmPassword + symbol,
                maxLength: PasswordPolicy.galleryLength
            )
        case .none:
            break
        }
        errorMessage = nil
        successMessage = nil
    }

    private func operatorAccessibilityLabel(_ symbol: String) -> String {
        switch symbol {
        case "+": return "加号"
        case "−": return "减号"
        case "×": return "乘号"
        case "÷": return "除号"
        default: return symbol
        }
    }

    private func advanceFocus(from field: Field) {
        switch field {
        case .auth:
            focusedField = .new
        case .new:
            focusedField = .confirm
        case .confirm:
            focusedField = nil
            if canSubmit {
                submit()
            }
        }
    }

    private func submit() {
        guard !isSubmitting else { return }
        errorMessage = nil
        successMessage = nil

        guard !authPassword.isEmpty else {
            errorMessage = "请输入\(kind.authPasswordTitle)。"
            return
        }
        guard !newPassword.isEmpty else {
            errorMessage = "请输入新密码。"
            return
        }
        guard newPassword == confirmPassword else {
            errorMessage = "两次输入的新密码不一致。"
            return
        }
        if kind == .gallery, newPassword == authPassword {
            errorMessage = "新密码不能与原密码相同。"
            return
        }

        switch kind {
        case .gallery:
            guard PasswordPolicy.isValidGalleryPassword(newPassword) else {
                errorMessage = "新图库解锁密码必须为 6 位，由数字和运算符（+ − × ÷）组成。"
                return
            }
            focusedField = nil
            isSubmitting = true
            appModel.changeGalleryPassword(oldPassword: authPassword, newPassword: newPassword) { result in
                isSubmitting = false
                switch result {
                case .success:
                    handleSuccess("图库解锁密码已修改为新的 6 位密码。下次解锁请使用新密码；导出密码保持不变。")
                case .failure(let error):
                    errorMessage = errorText(error)
                }
            }
        case .export:
            guard PasswordPolicy.isValidExportPassword(newPassword) else {
                errorMessage = "新导出密码必须为 \(PasswordPolicy.exportPasswordRuleText)。"
                return
            }
            focusedField = nil
            isSubmitting = true
            appModel.changeExportPassword(galleryPassword: authPassword, newPassword: newPassword) { result in
                isSubmitting = false
                switch result {
                case .success:
                    handleSuccess("导出密码已修改。之后加密导出将默认使用新密码；图库解锁密码保持不变。")
                case .failure(let error):
                    if let passwordError = error as? PasswordServiceError,
                       passwordError == .newPasswordMatchesOld {
                        errorMessage = "新导出密码不能与原导出密码相同。"
                    } else {
                        errorMessage = errorText(error)
                    }
                }
            }
        }
    }

    private func handleSuccess(_ message: String) {
        authPassword = ""
        newPassword = ""
        confirmPassword = ""
        successMessage = message
        errorMessage = nil
    }

    private func errorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
