import Foundation

enum FreshnessLevel: Equatable, Sendable {
    /// <= 20s since latest block & healthy RPC
    case fresh
    /// 20s ..< 60s stale
    case warning
    /// >= 60s stale or RPC failure
    case critical
}

struct AeroPositionDetail: Identifiable, Equatable, Sendable {
    var id: String { "\(gaugeAddress.lowercased())-\(tokenID)" }

    let tokenID: String
    let poolAddress: String
    let gaugeAddress: String
    let token0Symbol: String
    let token1Symbol: String
    let tickSpacing: Int
    let tickLower: Int
    let tickUpper: Int
    let currentTick: Int
    let inRange: Bool

    let amount0: Double
    let amount1: Double
    let liquidityUSD: Double?

    let priceUnitLabel: String
    let currentPrice: Double
    let rangeMinPrice: Double
    let rangeMaxPrice: Double

    let earnedReward: Double
    let deferredReward: Double
}

struct KeyMetric: Identifiable, Equatable, Sendable {
    var id: String { label }
    let label: String
    let value: String
    let secondary: String?
}

struct MonitorSnapshot: Equatable, Sendable {
    let monitorID: UUID
    let fetchedAt: Date
    let blockNumber: UInt64
    let blockTimestamp: TimeInterval
    let chainID: UInt64
    let usedMulticall3: Bool
    let usedRPCURL: String
    let usedRPCLabel: String
    let latencyMs: Int

    /// Raw numeric values so status bar formatting can update live on any display-option change!
    let rawPrimaryAmount: Double?
    let rawPrimarySymbol: String?
    let rawUSDValue: Double?
    let rawDailyAmount: Double?

    let statusBarText: String
    let statusBarBadgeWarning: Bool

    let heroTitle: String
    let heroPrimaryValue: String
    let heroSecondaryValue: String?

    let dailyRateText: String?
    let estimatedAPRPercent: Double?

    let priceSourceSummary: String?

    let metrics: [KeyMetric]
    let aeroPositions: [AeroPositionDetail]
    let note: String?

    func formattedStatusBarText(using options: StatusBarDisplayOptions) -> String {
        options.format(
            amount: rawPrimaryAmount,
            symbol: rawPrimarySymbol,
            usd: rawUSDValue,
            dailyAmount: rawDailyAmount,
            aprPercent: estimatedAPRPercent
        )
    }

    func renderedStatusBarContent(using options: StatusBarDisplayOptions) -> StatusBarRenderedContent {
        options.renderContent(
            amount: rawPrimaryAmount,
            symbol: rawPrimarySymbol,
            usd: rawUSDValue,
            dailyAmount: rawDailyAmount,
            aprPercent: estimatedAPRPercent
        )
    }

    func blockAgeSeconds(at now: Date = Date()) -> Int {
        guard blockTimestamp > 0 else {
            return max(0, Int(now.timeIntervalSince(fetchedAt)))
        }
        return max(0, Int(now.timeIntervalSince1970 - blockTimestamp))
    }

    func fetchAgeSeconds(at now: Date = Date()) -> Int {
        max(0, Int(now.timeIntervalSince(fetchedAt)))
    }

    func freshnessLevel(at now: Date = Date(), hasError: Bool = false) -> FreshnessLevel {
        if hasError { return .critical }
        let effectiveAge = max(blockAgeSeconds(at: now), fetchAgeSeconds(at: now))
        if effectiveAge >= 60 { return .critical }
        if effectiveAge > 20 { return .warning }
        return .fresh
    }
}

enum MonitorLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded(MonitorSnapshot)
    case failed(String, lastSnapshot: MonitorSnapshot?)

    var latestSnapshot: MonitorSnapshot? {
        switch self {
        case .loaded(let snap): return snap
        case .failed(_, let last): return last
        case .idle, .loading: return nil
        }
    }

    var errorMessage: String? {
        if case .failed(let msg, _) = self { return msg }
        return nil
    }
}

enum NumberFormatterUtil {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func formatToken(_ value: Double, maxDecimals: Int? = nil) -> String {
        let absVal = abs(value)
        let decimals: Int
        if let maxDecimals {
            decimals = maxDecimals
        } else if absVal >= 1000 {
            decimals = 2
        } else if absVal >= 10 {
            decimals = 3
        } else if absVal >= 0.01 {
            decimals = 4
        } else if absVal == 0 {
            decimals = 2
        } else {
            decimals = 6
        }
        return String(format: "%.\(decimals)f", value)
    }

    static func formatCompactToken(_ value: Double) -> String {
        let absVal = abs(value)
        if absVal >= 1000 {
            return String(format: "%.1f", value)
        } else if absVal >= 10 {
            return String(format: "%.2f", value)
        } else if absVal >= 0.1 {
            return String(format: "%.3f", value)
        } else {
            return String(format: "%.4f", value)
        }
    }

    static func formatUSD(_ value: Double) -> String {
        let absVal = abs(value)
        if absVal >= 1000 {
            let f = NumberFormatter()
            f.locale = posixLocale
            f.numberStyle = .decimal
            f.minimumFractionDigits = 0
            f.maximumFractionDigits = 0
            let s = f.string(from: NSNumber(value: value)) ?? String(format: "%.0f", value)
            return "$\(s)"
        } else if absVal >= 1 {
            return String(format: "$%.2f", value)
        } else {
            return String(format: "$%.4f", value)
        }
    }

    static func formatRelativeAge(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 {
            return "\(s)秒前"
        }
        let m = s / 60
        let remS = s % 60
        if m < 60 {
            return remS == 0 ? "\(m)分钟前" : "\(m)分\(remS)秒前"
        }
        let h = m / 60
        let remM = m % 60
        return "\(h)小时\(remM)分前"
    }

    static func shortAddress(_ address: String) -> String {
        let s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count > 14 else { return s }
        return "\(s.prefix(6))…\(s.suffix(4))"
    }
}
