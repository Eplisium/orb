import Foundation
import ORBCore

/// ORBCore's model-browser `SortOrder` collides with Foundation's `SortOrder`
/// now that it lives in another module (inside one module the local type
/// shadowed Foundation's). This keeps the app resolving the name to ORB's own.
typealias SortOrder = ORBCore.SortOrder
