import Foundation
import Combine

/// Which provider limits are allowed to appear in the menu bar.
///
/// Both levels default to visible. A provider master toggle hides every row of
/// that provider; a row toggle hides one limit. Row keys are
/// `"<provider.id>|<rowID>"`.
@MainActor
final class MenuBarVisibility: ObservableObject {
    struct Selection: Equatable {
        var hiddenProviders: Set<String> = []
        var hiddenRows: Set<String> = []

        static let allVisible = Selection()

        func isProviderVisible(_ provider: MenuBarSegment.Provider) -> Bool {
            !hiddenProviders.contains(provider.id)
        }

        func isRowEnabled(provider: MenuBarSegment.Provider, rowID: String) -> Bool {
            !hiddenRows.contains(Self.rowKey(provider: provider, rowID: rowID))
        }

        func isRowVisible(provider: MenuBarSegment.Provider, rowID: String) -> Bool {
            isProviderVisible(provider) && isRowEnabled(provider: provider, rowID: rowID)
        }

        static func rowKey(provider: MenuBarSegment.Provider, rowID: String) -> String {
            "\(provider.id)|\(rowID)"
        }
    }

    static let shared = MenuBarVisibility()

    @Published private(set) var selection: Selection

    private let defaults: UserDefaults
    private static let providersKey = "menuBar.hiddenProviders"
    private static let rowsKey = "menuBar.hiddenRows"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.selection = Selection(
            hiddenProviders: Set(defaults.stringArray(forKey: Self.providersKey) ?? []),
            hiddenRows: Set(defaults.stringArray(forKey: Self.rowsKey) ?? [])
        )
    }

    func setProvider(_ provider: MenuBarSegment.Provider, visible: Bool) {
        var next = selection
        if visible {
            next.hiddenProviders.remove(provider.id)
        } else {
            next.hiddenProviders.insert(provider.id)
        }
        selection = next
        persist()
    }

    func setRow(provider: MenuBarSegment.Provider, rowID: String, visible: Bool) {
        let key = Selection.rowKey(provider: provider, rowID: rowID)
        var next = selection
        if visible {
            next.hiddenRows.remove(key)
        } else {
            next.hiddenRows.insert(key)
        }
        selection = next
        persist()
    }

    private func persist() {
        defaults.set(Array(selection.hiddenProviders).sorted(), forKey: Self.providersKey)
        defaults.set(Array(selection.hiddenRows).sorted(), forKey: Self.rowsKey)
    }
}
