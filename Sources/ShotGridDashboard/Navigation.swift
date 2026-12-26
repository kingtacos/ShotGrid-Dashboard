import Foundation

/// The Details panel's tabs. Stored as "detailsTab" (and per list in "detailsTabs");
/// the Run tab keeps its old stored name, "caches", so saved choices still load.
enum DetailsTab: String, CaseIterable {
    case notes
    case history
    case run = "caches"

    static let key = "detailsTab"

    /// Switches the panel to this tab (from the card, the status pill, the tests).
    static func show(_ tab: DetailsTab) { Demo.defaults.set(tab.rawValue, forKey: key) }
}

/// What the window shows: a list's section id ("ready", "revisions", …) or one of the
/// full views that replace the lists. Stored as "currentList".
enum ListID {
    static let key = "currentList"
    static let inbox = "inbox"
    static let review = "review"
    static let done = "done"

    /// The inbox, Review hub, and Done tab cover the lists; the last list stays built behind them.
    static func coversLists(_ id: String) -> Bool { id == inbox || id == review || id == done }

    static func show(_ id: String) { Demo.defaults.set(id, forKey: key) }
}
