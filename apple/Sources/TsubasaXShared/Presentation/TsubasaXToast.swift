import Foundation

public enum TsubasaXToastStyle: Sendable, Equatable {
    case success
    case info
    case warning
    case error
}

public struct TsubasaXToastItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let style: TsubasaXToastStyle
    public let message: String

    public init(id: UUID = UUID(), style: TsubasaXToastStyle = .info, message: String) {
        self.id = id
        self.style = style
        self.message = message
    }
}
