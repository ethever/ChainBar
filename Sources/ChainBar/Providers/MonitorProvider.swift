import Foundation

enum FetchMode: Sendable {
    /// Minimal RPC payload used while sitting in the menu bar (Popover & Main Window closed)
    case lightweight
    /// Complete detail refresh used on startup, when opening UI, or periodically in background
    case full
}

protocol MonitorProvider: Sendable {
    func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot
}

enum MonitorProviderRegistry {
    static let aeroProvider = AeroRewardsProvider()
    static let tokenBalanceProvider = TokenBalanceProvider()
    static let customCallProvider = CustomCallProvider()

    static func provider(for kind: TemplateKind) -> any MonitorProvider {
        switch kind {
        case .aeroRewards: return aeroProvider
        case .tokenBalance: return tokenBalanceProvider
        case .customEthCall: return customCallProvider
        }
    }
}
