import SwiftUI

enum PasswordChangeKind: Equatable {
    case gallery
    case export

    var navigationTitle: String {
        switch self {
        case .gallery: return "修改图库解锁密码"
        case .export: return "修改导出密码"
        }
    }

    var oldPasswordTitle: String {
        switch self {
        case .gallery: return "原图库解锁密码"
        case .export: return "原导出密码"
        }
    }

    var newPasswordTitle: String {
        switch self {
        case .gallery: return "新图库解锁密码（6 位数字或运算符）"
        case .export: return "新导出密码（4–128 位）"
        }
    }

    var confirmPasswordTitle: String {
        switch self {
        case .gallery: return "再次输入新图库解锁密码"
        case .export: return "再次输入新导出密码"
        }
    }

    var oldPlaceholder: String {
        switch self {
        case .gallery: return "输入原解锁密码"
        case .export: return "输入原导出密码"
        }
    }

    var newPlaceholder: String {
        switch self {
        case .gallery: return "输入 6 位新密码（数字或 + − × ÷）"
        case .export: return "输入 4–128 位新密码"
        }
    }

    var confirmPlaceholder: String {
        switch self {
        case .gallery: return "再次输入 6 位新密码"
        case .export: return "再次输入新密码"
        }
    }
}

/// Independent password change form. Verifies the original password of the selected
/// password type first, then writes only that type's Keychain material.
struct ChangePasswordView: View {
    let kind: PasswordChangeKind

    @EnvironmentObject private var appModel: AppModel
    @State private var oldPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var isSubmitting = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case old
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
                    title: kind.oldPasswordTitle,
                    placeholder: kind.oldPlaceholder,
                    text: $oldPassword,
                    field: .old,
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
                Text("验证并修改")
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
                if kind == .gallery {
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
                return "当前图库解锁密码仍为默认密码 000000。请先在“原图库解锁密码”中输入 000000，再设置只有你知道的新密码。新密码必须为 6 位，由数字 0–9 和运算符 + − × ÷ 组合而成；在计算器输入后按 = 解锁。"
            }
            if appModel.isLegacyGalleryPassword {
                return "当前图库使用旧版纯数字解锁密码（4–12 位），仍可正常解锁。验证原密码后，请将新密码设置为 6 位数字与运算符（+ − × ÷）组合。此操作只更换图库解锁密码，不会重新加密图库文件，也不会影响导出密码。"
            }
            return "修改前必须验证原图库解锁密码。新密码必须为 6 位，由数字 0–9 和运算符 + − × ÷ 组合而成；在计算器输入后按 = 解锁。此操作只更换图库解锁密码，不会重新加密图库文件，也不会影响导出密码。"
        case .export:
            if appModel.isDefaultExportPassword {
                return "当前导出密码仍为初始默认值 0000。请先在“原导出密码”中输入 0000，再设置独立的导出密码。新密码长度为 4–128 位，不能包含换行或控制字符。"
            }
            return "修改前必须验证原导出密码。新密码长度为 4–128 位，不能包含换行或控制字符。导出密码只用于 .zip / .7z 导出加密，与图库解锁密码完全独立，也不会影响已导出的压缩包。"
        }
    }

    private var footerText: String {
        switch kind {
        case .gallery:
            return "密码不会以明文保存在任何偏好设置中：钥匙串只保存加盐派生校验值与包裹后的图库主密钥。"
        case .export:
            return "导出密码独立保存在钥匙串的独立条目中，仅用于生成加密压缩包。"
        }
    }

    private var canSubmit: Bool {
        !oldPassword.isEmpty && !newPassword.isEmpty && !confirmPassword.isEmpty && newPassword == confirmPassword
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
                .keyboardType(kind == .gallery ? .numberPad : .default)
                .onSubmit {
                    advanceFocus(from: field)
                }
                .onChange(of: text.wrappedValue) { _, newValue in
                    if kind == .gallery {
                        let limit = field == .old ? PasswordPolicy.legacyGalleryMaxLength : PasswordPolicy.galleryLength
                        let filtered = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: limit)
                        if filtered != newValue {
                            text.wrappedValue = filtered
                        }
                    } else if newValue.count > PasswordPolicy.exportMaxLength {
                        text.wrappedValue = String(newValue.prefix(PasswordPolicy.exportMaxLength))
                    }
                    errorMessage = nil
                    successMessage = nil
                }
        }
        .padding(.vertical, 3)
    }

    private func insertGallerySymbol(_ symbol: String) {
        switch focusedField {
        case .old:
            oldPassword = PasswordPolicy.normalizeGalleryInput(
                oldPassword + symbol,
                maxLength: PasswordPolicy.legacyGalleryMaxLength
            )
        case .new:
            newPassword = PasswordPolicy.normalizeGalleryInput(
                newPassword + symbol,
                maxLength: PasswordPolicy.galleryLength
            )
        case .confirm:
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
        case .old:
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
        errorMessage = nil
        successMessage = nil

        guard !oldPassword.isEmpty else {
            errorMessage = "请输入\(kind.oldPasswordTitle)。"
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
        guard newPassword != oldPassword else {
            errorMessage = "新密码不能与原密码相同。"
            return
        }

        focusedField = nil
        isSubmitting = true
        defer { isSubmitting = false }

        switch kind {
        case .gallery:
            guard PasswordPolicy.isValidGalleryPassword(newPassword) else {
                errorMessage = "新图库解锁密码必须为 6 位，由数字和运算符（+ − × ÷）组成。"
                return
            }
            do {
                try appModel.changeGalleryPassword(oldPassword: oldPassword, newPassword: newPassword)
                handleSuccess("图库解锁密码已修改为新的 6 位密码。下次解锁请使用新密码；导出密码保持不变。")
            } catch {
                errorMessage = errorText(error)
            }
        case .export:
            guard PasswordPolicy.isValidExportPassword(newPassword) else {
                errorMessage = "新导出密码长度必须为 4–128 位，且不能包含换行或控制字符。"
                return
            }
            do {
                try appModel.changeExportPassword(oldPassword: oldPassword, newPassword: newPassword)
                handleSuccess("导出密码已修改。之后导出将默认使用新密码；图库解锁密码保持不变。")
            } catch {
                errorMessage = errorText(error)
            }
        }
    }

    private func handleSuccess(_ message: String) {
        oldPassword = ""
        newPassword = ""
        confirmPassword = ""
        successMessage = message
        errorMessage = nil
    }

    private func errorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
