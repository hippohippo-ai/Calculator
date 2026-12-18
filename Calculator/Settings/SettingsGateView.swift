import SwiftUI

/// Password gate presented before the Settings menu. Every entry point to Settings opens
/// this view as a sheet; `SettingsView` only appears after the current gallery unlock
/// password is verified. Face ID is deliberately not offered here because the Settings
/// menu is specified to unlock with the unlock password itself.
struct SettingsGateView: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var password = ""
    @State private var errorMessage: String?
    @State private var isVerifying = false
    @State private var isUnlocked = false
    @FocusState private var isFieldFocused: Bool

    private var maxLength: Int {
        appModel.isLegacyGalleryPassword ? PasswordPolicy.legacyGalleryMaxLength : PasswordPolicy.galleryLength
    }

    private var minimumLength: Int {
        appModel.isLegacyGalleryPassword ? PasswordPolicy.legacyGalleryMinLength : PasswordPolicy.galleryLength
    }

    var body: some View {
        Group {
            if isUnlocked {
                SettingsView()
            } else {
                gateContent
            }
        }
    }

    private var gateContent: some View {
        NavigationStack {
            ZStack {
                AppTheme.background
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 22) {
                        VStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .fill(AppTheme.accent.opacity(0.14))
                                    .frame(width: 76, height: 76)
                                Image(systemName: "lock.shield.fill")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundColor(AppTheme.accent)
                            }
                            Text("设置已锁定")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundColor(AppTheme.label)
                            Text("输入当前图库解锁密码后，才能进入设置菜单。")
                                .font(.system(size: 13))
                                .foregroundColor(AppTheme.secondaryLabel)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 28)

                        VStack(alignment: .leading, spacing: 12) {
                            Text("图库解锁密码")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(AppTheme.secondaryLabel)

                            SecureField("输入解锁密码", text: $password)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(AppTheme.label)
                                .focused($isFieldFocused)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.numberPad)
                                .submitLabel(.done)
                                .onSubmit { verify() }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(AppTheme.elevated)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .onChange(of: password) { _, newValue in
                                    let normalized = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: maxLength)
                                    if normalized != newValue {
                                        password = normalized
                                    }
                                    errorMessage = nil
                                }

                            VStack(alignment: .leading, spacing: 8) {
                                Text(appModel.isLegacyGalleryPassword
                                     ? "旧版密码为 4–12 位纯数字；新密码为 6 位数字或运算符（+ − × ÷）组合。"
                                     : "6 位数字或运算符（+ − × ÷）组合。")
                                    .font(.system(size: 11))
                                    .foregroundColor(AppTheme.tertiaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)

                                if !appModel.isLegacyGalleryPassword {
                                    HStack(spacing: 8) {
                                        ForEach(PasswordPolicy.galleryOperators, id: \.self) { symbol in
                                            Button {
                                                append(symbol)
                                            } label: {
                                                Text(symbol)
                                                    .font(.system(size: 18, weight: .semibold))
                                                    .foregroundColor(AppTheme.label)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 40)
                                                    .background(AppTheme.elevated)
                                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(isVerifying || password.count >= maxLength)
                                            .accessibilityLabel(operatorAccessibilityLabel(symbol))
                                        }
                                    }
                                }
                            }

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

                            Button(action: verify) {
                                HStack(spacing: 8) {
                                    if isVerifying {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white)
                                    }
                                    Text(isVerifying ? "正在验证…" : "解锁设置")
                                        .font(.system(size: 16, weight: .semibold))
                                }
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(canSubmit ? AppTheme.accent : AppTheme.accent.opacity(0.35))
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSubmit || isVerifying)
                        }
                        .padding(16)
                        .background(AppTheme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isVerifying)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if !appModel.isLegacyGalleryPassword {
                        ForEach(PasswordPolicy.galleryOperators, id: \.self) { symbol in
                            Button(symbol) {
                                append(symbol)
                            }
                            .accessibilityLabel(operatorAccessibilityLabel(symbol))
                        }
                    }
                    Spacer()
                    Button("完成") {
                        isFieldFocused = false
                    }
                }
            }
        }
    }

    private var canSubmit: Bool {
        !password.isEmpty
            && password.count >= minimumLength
            && password.count <= maxLength
            && !isVerifying
    }

    private func append(_ symbol: String) {
        guard !appModel.isLegacyGalleryPassword, password.count < maxLength else { return }
        password = PasswordPolicy.normalizeGalleryInput(password + symbol, maxLength: maxLength)
        errorMessage = nil
    }

    private func verify() {
        guard canSubmit else { return }
        isFieldFocused = false
        errorMessage = nil
        isVerifying = true
        appModel.verifyGalleryPassword(password) { isValid in
            isVerifying = false
            if isValid {
                password = ""
                withAnimation(.easeInOut(duration: 0.18)) {
                    isUnlocked = true
                }
            } else {
                errorMessage = appModel.isLegacyGalleryPassword
                    ? "解锁密码不正确。"
                    : "解锁密码不正确，请输入 6 位数字或运算符（+ − × ÷）组合。"
                password = ""
                isFieldFocused = true
            }
        }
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
}
