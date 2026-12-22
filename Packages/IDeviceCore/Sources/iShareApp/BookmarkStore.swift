import Foundation
import SwiftUI

/// User-saved folder paths ("bookmarks"), persisted between launches.
/// Shown in the sidebar Bookmarks section and the Bookmarks menu.
@MainActor
final class BookmarkStore: ObservableObject {
    @Published var paths: [String] = [] {
        didSet { UserDefaults.standard.set(paths, forKey: Self.key) }
    }

    private static let key = "ishare.bookmarks"

    init() {
        paths = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func isBookmarked(_ path: String) -> Bool { paths.contains(path) }

    func toggle(_ path: String) {
        if let index = paths.firstIndex(of: path) {
            paths.remove(at: index)
        } else {
            paths.append(path)
        }
    }

    func remove(_ path: String) {
        paths.removeAll { $0 == path }
    }

    func clearAll() {
        paths.removeAll()
    }
}
