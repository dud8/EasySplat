import SwiftUI

struct EmptyStateView: View {
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?
    var isActionEnabled = true

    var body: some View {
        VStack(spacing: Theme.Spacing.medium) {
            Text(message)
                .font(.system(size: Theme.FontSize.body))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .disabled(!isActionEnabled)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}
