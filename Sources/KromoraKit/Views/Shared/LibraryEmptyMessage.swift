import SwiftUI

/// Why a filtered Library shows nothing, and the way back.
///
/// A library that is simply empty has no case here: the grid's own empty state covers it.
enum LibraryEmptyMessage: Equatable, CaseIterable {
    case noPicks
    case nothingRejected
    case noMatches

    /// The message for an empty grid under `query`, or `nil` when nothing is filtering it.
    init?(query: LibraryQuery) {
        guard query.hasActiveFilters else { return nil }
        // Picks and Rejected speak for themselves only when they are the whole filter.
        var others = query
        others.filter.flag = .all
        switch query.filter.flag {
        case .picks where !others.hasActiveFilters: self = .noPicks
        case .rejected where !others.hasActiveFilters: self = .nothingRejected
        default: self = .noMatches
        }
    }

    var title: String {
        switch self {
        case .noPicks: "No picks yet"
        case .nothingRejected: "Nothing rejected"
        case .noMatches: "No photos match these filters"
        }
    }

    var detail: String? {
        switch self {
        case .noPicks: "Hold a photo and tap Pick to keep it here."
        case .nothingRejected: "Hold a photo and tap Reject to set it aside."
        case .noMatches: nil
        }
    }

    var symbol: String {
        switch self {
        case .noPicks: "flag"
        case .nothingRejected: "xmark.circle"
        case .noMatches: "line.3.horizontal.decrease.circle"
        }
    }

    var actionTitle: String {
        switch self {
        case .noPicks, .nothingRejected: "Show All Photos"
        case .noMatches: "Clear Filters"
        }
    }
}

struct LibraryEmptyMessageView: View {
    let message: LibraryEmptyMessage
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: message.symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message.title)
                .font(.headline)
            if let detail = message.detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button(message.actionTitle, action: action)
                .buttonStyle(.bordered)
                .tint(KromoraTheme.primaryAccent)
                .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)
        .padding(16)
    }
}
