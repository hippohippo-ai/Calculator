import SwiftUI

/// Shared visual tokens. All colors are adaptive system colors unless noted, and the app
/// uses a consistent dark appearance set at the root view.
enum AppTheme {
    static let accent = Color(red: 0.31, green: 0.62, blue: 1.0)
    static let orange = Color(red: 1.0, green: 0.58, blue: 0.0)
    static let danger = Color(red: 1.0, green: 0.31, blue: 0.27)
    static let warning = Color(red: 1.0, green: 0.68, blue: 0.18)
    static let success = Color(red: 0.22, green: 0.80, blue: 0.47)

    static let background = Color(.systemGroupedBackground)
    static let secondaryBackground = Color(.secondarySystemBackground)
    static let card = Color(.secondarySystemGroupedBackground)
    static let elevated = Color(.tertiarySystemGroupedBackground)
    static let label = Color(.label)
    static let secondaryLabel = Color(.secondaryLabel)
    static let tertiaryLabel = Color(.tertiaryLabel)
    static let separator = Color(.separator)
}

extension View {
    /// Rounded card surface used for list rows, banners and form-like content.
    func cardStyle(cornerRadius: CGFloat = 16, padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    /// Applies a context menu only when `condition` is true.
    @ViewBuilder
    func contextMenuIf<MenuContent: View>(
        _ condition: Bool,
        @ViewBuilder menuItems: () -> MenuContent
    ) -> some View {
        if condition {
            self.contextMenu(menuItems: menuItems)
        } else {
            self
        }
    }
}

/// Small rounded square icon used in settings rows and section headers.
struct IconBadge: View {
    let systemName: String
    var color: Color = AppTheme.accent
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }
}

/// Text-only capsule button used for quick actions on the vault screen.
struct QuickActionChip: View {
    let title: String
    let systemImage: String
    var tint: Color = AppTheme.accent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(tint.opacity(0.14))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}
