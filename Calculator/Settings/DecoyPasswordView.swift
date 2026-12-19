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

    /// In the decoy session the page must look like a primary vault with no decoy
    /// configured, never revealing that the real decoy already exists.
    private var showsConfiguredState: Bool {
        appModel.hasDecoyVaultConfigured && !appModel.isDecoySession
    }

    var body: some View {
        Form {
            if showsConfiguredState {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(AppTheme.success)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("诱饵图库已开启")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(AppTheme.label)
                            Text("在计算器输入诱饵密码并长按 = 即可进入独立的诱饵图库。主图库与诱饵图库的数据、索引和主密钥完全隔离。")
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
                    passwordField(
                        title: "主图库解锁密码",
                        placeholder: "输入当前主图库解锁密码",
                        text: $primaryPassword,
                        field: .primary,
                        allowOperators: !appModel.isLegacyGalleryPassword,
                        maxLength: PasswordPolicy.legacyGalleryMaxLength
                    )
                } header: {
                    Text("验证主图库")
                } footer: {
                    Text("设置诱饵图库前需要先验证当前主图库解锁密码。")
                }

                Section {
                    passwordField(
                        title: "诱饵密码（6 位数字或 + − × ÷）",
                        placeholder: "输入 6 位诱饵密码",
                        text: $decoyPassword,
                        field: .decoy,
                        allowOperators: true,
                        maxLength: PasswordPolicy.galleryLength
                    )
                    passwordField(
                        title: "再次输入诱饵密码",
                        placeholder: "再次输入 6 位诱饵密码",
                        text: $confirmDecoyPassword,
                        field: .confirm,
                        allowOperators: true,
                        maxLength: PasswordPolicy.galleryLength
                    )
                } header: {
                    Text("设置诱饵密码")
                } footer: {
                    Text("诱饵密码必须为 6 位，由数字和运算符（+ − × ÷）组成，且不能与主图库密码相同。点输入框下方的运算符按钮即可输入运算符。请务必记住该密码；忘记后无法从主图库恢复诱饵图库内容。")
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
                    .disabled(isSubmitting)

                    if let requirement = unmetRequirement {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundColor(AppTheme.secondaryLabel)
                                .padding(.top, 1)
                            Text(requirement.message)
                                .font(.system(size: 12))
                                .foregroundColor(AppTheme.secondaryLabel)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } footer: {
                    Text("开启后，在计算器输入诱饵密码并长按 = 即可进入独立的诱饵图库。")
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

    // MARK: - Fields

    @ViewBuilder
    private func passwordField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        field: Field,
        allowOperators: Bool,
        maxLength: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
            SecureField(placeholder, text: text)
                .font(.system(size: 16))
                .focused($focusedField, equals: field)
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: text.wrappedValue) { _, newValue in
                    let filtered = PasswordPolicy.normalizeGalleryInput(newValue, maxLength: maxLength)
                    if filtered != newValue {
                        text.wrappedValue = filtered
                    }
                    errorMessage = nil
                    successMessage = nil
                }
            if allowOperators {
                HStack(spacing: 8) {
                    ForEach(PasswordPolicy.galleryOperators, id: \.self) { symbol in
                        Button {
                            append(symbol, to: text, maxLength: maxLength, focus: field)
                        } label: {
                            Text(symbol)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(AppTheme.accent)
                                .frame(width: 40, height: 32)
                                .background(AppTheme.accent.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(operatorAccessibilityLabel(symbol))
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Validation

    private struct UnmetRequirement {
        let message: String
        let field: Field
    }

    /// The first unmet requirement for enabling the decoy vault, or nil when the form is ready.
    private var unmetRequirement: UnmetRequirement? {
        if primaryPassword.isEmpty {
            return UnmetRequirement(message: "请先输入当前主图库解锁密码。", field: .primary)
        }
        if decoyPassword.isEmpty {
            return UnmetRequirement(message: "请设置 6 位诱饵密码（数字或 + − × ÷）。", field: .decoy)
        }
        if !PasswordPolicy.isValidGalleryPassword(decoyPassword) {
            return UnmetRequirement(
                message: "诱饵密码需为 6 位，只能包含数字和 + − × ÷，当前已输入 \(decoyPassword.count) 位。",
                field: .decoy
            )
        }
        if confirmDecoyPassword.isEmpty {
            return UnmetRequirement(message: "请再次输入诱饵密码。", field: .confirm)
        }
        if confirmDecoyPassword != decoyPassword {
            return UnmetRequirement(message: "两次输入的诱饵密码不一致。", field: .confirm)
        }
        if decoyPassword == primaryPassword {
            return UnmetRequirement(message: "诱饵密码不能与主图库解锁密码相同。", field: .decoy)
        }
        return nil
    }

    private func append(_ symbol: String, to text: Binding<String>, maxLength: Int, focus field: Field) {
        text.wrappedValue = PasswordPolicy.normalizeGalleryInput(text.wrappedValue + symbol, maxLength: maxLength)
        focusedField = field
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
        errorMessage = nil
        successMessage = nil
        if let requirement = unmetRequirement {
            focusedField = requirement.field
            errorMessage = requirement.message
            return
        }
        focusedField = nil
        isSubmitting = true
        appModel.configureDecoyPassword(primaryPassword: primaryPassword, decoyPassword: decoyPassword) { result in
            isSubmitting = false
            switch result {
            case .success:
                primaryPassword = ""
                decoyPassword = ""
                confirmDecoyPassword = ""
                successMessage = "诱饵图库已开启。下次在计算器输入诱饵密码并长按 = 即可进入。"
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
        appModel.removeDecoyVault { removed in
            isSubmitting = false
            if removed {
                successMessage = "诱饵图库已停用，相关加密数据已擦除。"
            } else {
                errorMessage = "诱饵图库的数据未能完全删除，请释放存储空间后重试。"
            }
        }
    }
}
