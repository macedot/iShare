import Foundation
import SwiftUI

/// User-saved folder paths, persisted between launches (Phase 4.0 dogfooding feedback).
@MainActor
final class FavoritesStore: ObservableObject {
    @Published var paths: [String] = [] {
        didSet { UserDefaults.standard.set(paths, forKey: Self.key) }
    }

    private static let key = "ishare.favorites"

    init() {
        paths = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func isFavorite(_ path: String) -> Bool { paths.contains(path) }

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
}
