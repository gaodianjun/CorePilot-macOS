import SwiftUI

enum AppSpacing {
    static let page: CGFloat = 24
    static let section: CGFloat = 16
    static let row: CGFloat = 12
    static let text: CGFloat = 4
    static let card: CGFloat = 16
}

struct PageHeader<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let actions: () -> Actions

    init(
        _ title: String,
        subtitle: String,
        @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .center, spacing: AppSpacing.section) {
            VStack(alignment: .leading, spacing: AppSpacing.text) {
                Text(title).font(.title2.bold())
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: AppSpacing.section)
            actions()
        }
        .padding(AppSpacing.page)
    }
}

struct ServiceStatusBadge: View {
    let status: BackgroundServiceStatus

    var body: some View {
        Label(status.title, systemImage: status.symbol)
            .font(.callout.weight(status == .requiresUpdate ? .bold : .semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(backgroundColor, in: Capsule())
            .accessibilityLabel(status.title)
    }

    private var foregroundColor: Color {
        switch status {
        case .synced, .syncedWithoutRules: .green
        case .pendingSync, .requiresUpdate: .orange
        case .disabled: .secondary
        }
    }

    private var backgroundColor: Color {
        switch status {
        case .synced, .syncedWithoutRules: .green.opacity(0.1)
        case .pendingSync, .requiresUpdate: .orange.opacity(0.13)
        case .disabled: .secondary.opacity(0.08)
        }
    }
}

struct InfoCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            content()
        }
        .padding(AppSpacing.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ListColumnHeader<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: AppSpacing.row) {
            content()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, AppSpacing.card)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.32))
        .accessibilityAddTraits(.isHeader)
    }
}
