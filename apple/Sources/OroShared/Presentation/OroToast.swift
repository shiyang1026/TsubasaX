import Foundation

public enum OroToastStyle: Sendable, Equatable {
    case success
    case info
    case warning
    case error
}

public struct OroToastItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let style: OroToastStyle
    public let message: String

    public init(id: UUID = UUID(), style: OroToastStyle = .info, message: String) {
        self.id = id
        self.style = style
        self.message = message
    }
}
