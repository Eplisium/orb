import Foundation

package enum PlaygroundMode: String, CaseIterable, Identifiable, Sendable {
    case agent = "Agent"
    case chat = "Chat"
    package var id: String { rawValue }
}
