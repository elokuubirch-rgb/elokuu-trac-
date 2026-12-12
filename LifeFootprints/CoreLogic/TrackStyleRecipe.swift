import Foundation

public struct TrackStyleRecipe: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let style: TrackStyle
}

public struct TrackStyleRecipeBook: Codable, Equatable, Sendable {
    public static let maximumCount = 20
    public static let maximumNameLength = 24
    public static let storageKey = "trackStyleRecipes"

    public private(set) var recipes: [TrackStyleRecipe] = []

    public init() {}

    public var isFull: Bool { recipes.count >= Self.maximumCount }

    @discardableResult
    public mutating func add(name: String, style: TrackStyle, id: UUID = UUID()) -> Bool {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(Self.maximumNameLength))
        guard !trimmed.isEmpty, !isFull else { return false }
        var stored = style
        stored.hiddenModes = []
        recipes.insert(TrackStyleRecipe(id: id, name: trimmed, style: stored), at: 0)
        return true
    }

    public mutating func remove(id: UUID) {
        recipes.removeAll { $0.id == id }
    }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    public static func decoded(_ data: Data?) -> TrackStyleRecipeBook {
        guard let data, var book = try? JSONDecoder().decode(TrackStyleRecipeBook.self, from: data)
        else { return TrackStyleRecipeBook() }
        book.recipes = Array(book.recipes.prefix(maximumCount))
        return book
    }

    public static func load(from defaults: UserDefaults = .standard) -> TrackStyleRecipeBook {
        decoded(defaults.data(forKey: storageKey))
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(encoded(), forKey: Self.storageKey)
    }
}
