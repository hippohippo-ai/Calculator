import SwiftUI

/// Primary-vault-only settings for creating or erasing the independent decoy vault.
/// The decoy vault has its own Keychain envelope and its own `.VaultDataDecoy/` tree.
struct DecoyPasswordView: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var primaryPassword = ""
    @State private var decoyPassword = ""
    @State private var confirmDecoyPassword = ""
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var isSubmitting = false
    @State private var showRemoveConfirmation = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case primary, decoy, confirm
    }

    var body: some View {
        Form {
            if appModel.hasDecoyVaultConfigured {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(AppTheme.success)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("诱饵图库已开启")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(AppTheme.label)
                            Text("在计算器输入诱饵密码并按 = 即可进入独立的诱饵图库。主图库与诱饵图库的数据、索引和主密钥完全隔离。")
                                .font(.system(size: 12))
                                .foregroundColor(AppTheme.secondaryLabel)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("当前状态")
                }

                Section {
                    Button(role: .destructive) {
                        showRemoveConfirmation = true
                    } label: {
                        HStack {
                            Spacer()
                            Text("停用并彻底擦除诱饵图库数据")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isSubmitting)
                } footer: {
                    Text("停用后会删除诱饵图库的密钥信封和全部加密文件，无法恢复。主图库不受影响。")
                }
            } else {
                Section {
                    SecureField("主图库解锁密码", text: $primaryPassword)
                        .focused($focusedField, equals: .primary)
                        .keyboardType(.numberPad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: primaryPassword) { _, newValue in
                            let filtered = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: PasswordPolicy.legacyGalleryMaxLength)
                            if filtered != newValue {
                                primaryPassword = filtered
                            }
                            errorMessage = nil
                            successMessage = nil
                        }
                } header: {
                    Text("验证主图库")
                } footer: {
                    Text("设置诱饵图库前需要先验证当前主图库解锁密码。")
                }

                Section {
                    SecureField("诱饵密码（6 位数字或 + − × ÷）", text: $decoyPassword)
                        .focused($focusedField, equals: .decoy)
                        .keyboardType(.numberPad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: decoyPassword) { _, newValue in
                            let filtered = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: PasswordPolicy.galleryLength)
                            if filtered != newValue {
                                decoyPassword = filtered
                            }
                            errorMessage = nil
                            successMessage = nil
                        }
                    SecureField("再次输入诱饵密码", text: $confirmDecoyPassword)
                        .focused($focusedField, equals: .confirm)
                        .keyboardType(.numberPad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: confirmDecoyPassword) { _, newValue in
                            let filtered = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: PasswordPolicy.galleryLength)
                            if filtered != newValue {
                                confirmDecoyPassword = filtered
                            }
                            errorMessage = nil
                            successMessage = nil
                        }
                } header: {
                    Text("设置诱饵密码")
                } footer: {
                    Text("诱饵密码必须为 6 位数字或运算符（+ − × ÷）组合，且不能与主图库密码相同。请务必记住该密码；忘记后无法从主图库恢复诱饵图库内容。")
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
                            Text(isSubmitting ? "正在创建…" : "开启诱饵图库")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(!canSubmit || isSubmitting)
                }
            }

            if let errorMessage = errorMessage {
                Section {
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
            }

            if let successMessage = successMessage {
                Section {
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
        .navigationTitle("诱饵图库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedField != .primary || !appModel.isLegacyGalleryPassword {
                    ForEach(PasswordPolicy.galleryOperators, id: \.self) { symbol in
                        Button(symbol) {
                            insert(symbol)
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
        .alert("停用诱饵图库", isPresented: $showRemoveConfirmation) {
            Button("取消", role: .cancel) {}
            Button("停用并擦除", role: .destructive) {
                removeDecoy()
            }
        } message: {
            Text("将永久删除诱饵图库的全部加密文件和密钥信封，无法恢复。主图库不受影响。")
        }
    }

    private var canSubmit: Bool {
        !primaryPassword.isEmpty
            && PasswordPolicy.isValidGalleryPassword(decoyPassword)
            && decoyPassword == confirmDecoyPassword
    }

    private func insert(_ symbol: String) {
        switch focusedField {
        case .primary:
            primaryPassword = PasswordPolicy.normalizeGalleryInput(
                primaryPassword + symbol,
                maxLength: PasswordPolicy.legacyGalleryMaxLength
            )
        case .decoy:
            decoyPassword = PasswordPolicy.normalizeGalleryInput(
                decoyPassword + symbol,
                maxLength: PasswordPolicy.galleryLength
            )
        case .confirm:
            confirmDecoyPassword = PasswordPolicy.normalizeGalleryInput(
                confirmDecoyPassword + symbol,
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

    private func submit() {
        guard !isSubmitting else { return }
        focusedField = nil
        errorMessage = nil
        successMessage = nil
        guard PasswordPolicy.isValidGalleryPassword(decoyPassword) else {
            errorMessage = "诱饵密码必须为 6 位，由数字和运算符（+ − × ÷）组成。"
            return
        }
        guard decoyPassword == confirmDecoyPassword else {
            errorMessage = "两次输入的诱饵密码不一致。"
            return
        }
        isSubmitting = true
        appModel.configureDecoyPassword(primaryPassword: primaryPassword, decoyPassword: decoyPassword) { result in
            isSubmitting = false
            switch result {
            case .success:
                primaryPassword = ""
                decoyPassword = ""
                confirmDecoyPassword = ""
                successMessage = "诱饵图库已开启。下次在计算器输入诱饵密码并按 = 即可进入。"
            case .failure(let error):
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func removeDecoy() {
        guard !isSubmitting else { return }
        errorMessage = nil
        successMessage = nil
        isSubmitting = true
        appModel.removeDecoyVault {
            isSubmitting = false
            successMessage = "诱饵图库已停用，相关加密数据已擦除。"
        }
    }
}
