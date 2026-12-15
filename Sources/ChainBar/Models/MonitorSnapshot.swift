import Foundation

enum FreshnessLevel: Equatable, Sendable {
    /// <= 20s since latest block & healthy RPC
    case fresh
    /// 20s ..< 60s stale
    case warning
    /// >= 60s stale or RPC failure
    case critical
}

struct ChainSourceHead: Identifiable, Equatable, Sendable {
    let sourceID: UUID
    let label: String
    let chainID: UInt64
    let blockNumber: UInt64
    let blockTimestamp: TimeInterval
    let usedMulticall3: Bool
    let usedRPCURL: String
    let usedRPCLabel: String
    let latencyMs: Int

    var id: UUID { sourceID }

    func blockAgeSeconds(at now: Date = Date()) -> Int {
        guard blockTimestamp > 0 else { return 0 }
        return max(0, Int(now.timeIntervalSince1970 - blockTimestamp))
    }
}

struct DiscoveredStakedPosition: Identifiable, Equatable, Sendable {
    let tokenID: String
    let chainLabel: String
    let poolAddress: String
    let gaugeAddress: String
    let token0Symbol: String
    let token1Symbol: String
    let decimals0: Int
    let decimals1: Int
    let tickSpacing: Int
    let inRange: Bool
    let liquidityUSD: Double?
    let earnedReward: Double
    let usesArrayEarned: Bool

    var id: String { "\(gaugeAddress.lowercased())-\(tokenID)" }

    init(
        tokenID: String,
        chainLabel: String,
        poolAddress: String,
        gaugeAddress: String,
        token0Symbol: String,
        token1Symbol: String,
        decimals0: Int = 18,
        decimals1: Int = 18,
        tickSpacing: Int,
        inRange: Bool,
        liquidityUSD: Double?,
        earnedReward: Double,
        usesArrayEarned: Bool = true
    ) {
        self.tokenID = tokenID
        self.chainLabel = chainLabel
        self.poolAddress = poolAddress
        self.gaugeAddress = gaugeAddress
        self.token0Symbol = token0Symbol
        self.token1Symbol = token1Symbol
        self.decimals0 = decimals0
        self.decimals1 = decimals1
        self.tickSpacing = tickSpacing
        self.inRange = inRange
        self.liquidityUSD = liquidityUSD
        self.earnedReward = earnedReward
        self.usesArrayEarned = usesArrayEarned
    }

    func toPinnedPosition() -> PinnedAeroPosition {
        PinnedAeroPosition(
            tokenID: tokenID,
            poolAddress: poolAddress,
            gaugeAddress: gaugeAddress,
            token0Symbol: token0Symbol,
            token1Symbol: token1Symbol,
            decimals0: decimals0,
            decimals1: decimals1,
            tickSpacing: tickSpacing,
            usesArrayEarned: usesArrayEarned
        )
    }
}

struct AeroPositionDetail: Identifiable, Equatable, Sendable {
    var id: String { "\(chainID)-\(gaugeAddress.lowercased())-\(tokenID)" }

    let chainID: UInt64
    let chainLabel: String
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

    init(
        chainID: UInt64 = 1,
        chainLabel: String = "ETH",
        tokenID: String,
        poolAddress: String,
        gaugeAddress: String,
        token0Symbol: String,
        token1Symbol: String,
        tickSpacing: Int,
        tickLower: Int,
        tickUpper: Int,
        currentTick: Int,
        inRange: Bool,
        amount0: Double,
        amount1: Double,
        liquidityUSD: Double?,
        priceUnitLabel: String,
        currentPrice: Double,
        rangeMinPrice: Double,
        rangeMaxPrice: Double,
        earnedReward: Double,
        deferredReward: Double
    ) {
        self.chainID = chainID
        self.chainLabel = chainLabel
        self.tokenID = tokenID
        self.poolAddress = poolAddress
        self.gaugeAddress = gaugeAddress
        self.token0Symbol = token0Symbol
        self.token1Symbol = token1Symbol
        self.tickSpacing = tickSpacing
        self.tickLower = tickLower
        self.tickUpper = tickUpper
        self.currentTick = currentTick
        self.inRange = inRange
        self.amount0 = amount0
        self.amount1 = amount1
        self.liquidityUSD = liquidityUSD
        self.priceUnitLabel = priceUnitLabel
        self.currentPrice = currentPrice
        self.rangeMinPrice = rangeMinPrice
        self.rangeMaxPrice = rangeMaxPrice
        self.earnedReward = earnedReward
        self.deferredReward = deferredReward
    }
}

struct KeyMetric: Identifiable, Equatable, Sendable {
    var id: String { label }
    let label: String
    let value: String
    let secondary: String?
}

struct GasTierQuote: Equatable, Sendable {
    let label: String
    let totalFeeGwei: Double
    let priorityFeeGwei: Double
    let ethCost: Double
    let usdCost: Double?
}

struct ChainClaimGas: Identifiable, Equatable, Sendable {
    let sourceID: String
    let chainID: UInt64
    let chainLabel: String
    let nativeSymbol: String
    let updatedAt: Date
    let blockNumber: UInt64
    let usedRPCLabel: String
    let gasUnits: UInt64
    let txCount: Int
    let isEstimatedFallback: Bool
    let baseFeeGwei: Double
    let l1DataFeeEth: Double
    let nativePriceUSD: Double?
    let slow: GasTierQuote
    let standard: GasTierQuote
    let fast: GasTierQuote
    let error: String?

    var id: String { "\(sourceID)-\(chainID)" }

    func updateAgeSeconds(at now: Date = Date()) -> Int {
        max(0, Int(now.timeIntervalSince(updatedAt)))
    }
}

struct ClaimGasReport: Equatable, Sendable {
    let updatedAt: Date
    let chains: [ChainClaimGas]

    func updateAgeSeconds(at now: Date = Date()) -> Int {
        max(0, Int(now.timeIntervalSince(updatedAt)))
    }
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
    /// LP 仓位超出价格区间标记（独立于 RPC 同步状态，可由 showOutOfRangeWarning 开关控制）
    let statusBarBadgeWarning: Bool
    /// 多链场景下部分链同步异常标记（始终视为延迟/警告，不受超区间警告开关影响）
    let hasPartialSyncWarning: Bool

    let heroTitle: String
    let heroPrimaryValue: String
    let heroSecondaryValue: String?

    let dailyRateText: String?
    let estimatedAPRPercent: Double?

    let priceSourceSummary: String?

    let metrics: [KeyMetric]
    let aeroPositions: [AeroPositionDetail]
    let chainHeads: [ChainSourceHead]
    /// 仅当旧版配置首次运行时触发了一次性自动发现，用于回写持久化到 config.json，之后运行期不再扫厂
    let autoPinnedBySourceID: [UUID: [PinnedAeroPosition]]
    let note: String?

    init(
        monitorID: UUID,
        fetchedAt: Date,
        blockNumber: UInt64,
        blockTimestamp: TimeInterval,
        chainID: UInt64,
        usedMulticall3: Bool,
        usedRPCURL: String,
        usedRPCLabel: String,
        latencyMs: Int,
        rawPrimaryAmount: Double?,
        rawPrimarySymbol: String?,
        rawUSDValue: Double?,
        rawDailyAmount: Double?,
        statusBarText: String,
        statusBarBadgeWarning: Bool,
        hasPartialSyncWarning: Bool = false,
        heroTitle: String,
        heroPrimaryValue: String,
        heroSecondaryValue: String?,
        dailyRateText: String?,
        estimatedAPRPercent: Double?,
        priceSourceSummary: String?,
        metrics: [KeyMetric],
        aeroPositions: [AeroPositionDetail],
        chainHeads: [ChainSourceHead] = [],
        autoPinnedBySourceID: [UUID: [PinnedAeroPosition]] = [:],
        note: String?
    ) {
        self.monitorID = monitorID
        self.fetchedAt = fetchedAt
        self.blockNumber = blockNumber
        self.blockTimestamp = blockTimestamp
        self.chainID = chainID
        self.usedMulticall3 = usedMulticall3
        self.usedRPCURL = usedRPCURL
        self.usedRPCLabel = usedRPCLabel
        self.latencyMs = latencyMs
        self.rawPrimaryAmount = rawPrimaryAmount
        self.rawPrimarySymbol = rawPrimarySymbol
        self.rawUSDValue = rawUSDValue
        self.rawDailyAmount = rawDailyAmount
        self.statusBarText = statusBarText
        self.statusBarBadgeWarning = statusBarBadgeWarning
        self.hasPartialSyncWarning = hasPartialSyncWarning
        self.heroTitle = heroTitle
        self.heroPrimaryValue = heroPrimaryValue
        self.heroSecondaryValue = heroSecondaryValue
        self.dailyRateText = dailyRateText
        self.estimatedAPRPercent = estimatedAPRPercent
        self.priceSourceSummary = priceSourceSummary
        self.metrics = metrics
        self.aeroPositions = aeroPositions
        self.chainHeads = chainHeads
        self.autoPinnedBySourceID = autoPinnedBySourceID
        self.note = note
    }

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
        if effectiveAge > 20 || hasPartialSyncWarning { return .warning }
        return .fresh
    }

    /// Exact delay until `freshnessLevel` transitions to the next worse state (21s -> `.warning`, 60s -> `.critical`),
    /// or `nil` when already `.critical`. Enables zero-polling one-shot freshness scheduling with zero idle wakeups.
    func nextFreshnessTransitionDelay(at now: Date = Date()) -> TimeInterval? {
        let level = freshnessLevel(at: now, hasError: false)
        if level == .critical { return nil }
        let anchor: Date = (blockTimestamp > 0)
            ? min(fetchedAt, Date(timeIntervalSince1970: blockTimestamp))
            : fetchedAt
        let targetAge: TimeInterval = (level == .fresh) ? 21.1 : 60.1
        return max(0.2, anchor.addingTimeInterval(targetAge).timeIntervalSince(now))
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

    static func formatGasUSD(_ value: Double) -> String {
        let absVal = abs(value)
        if absVal >= 10 {
            return String(format: "$%.1f", value)
        } else if absVal >= 0.01 {
            return String(format: "$%.2f", value)
        } else if absVal >= 0.001 {
            return String(format: "$%.3f", value)
        } else if absVal > 0 {
            return "<$0.001"
        } else {
            return "$0.00"
        }
    }

    static func formatGwei(_ gwei: Double) -> String {
        if gwei >= 100 {
            return String(format: "%.0f", gwei)
        } else if gwei >= 10 {
            return String(format: "%.1f", gwei)
        } else if gwei >= 0.1 {
            return String(format: "%.2f", gwei)
        } else if gwei >= 0.001 {
            return String(format: "%.3f", gwei)
        } else {
            return String(format: "%.4f", gwei)
        }
    }

    static func formatGasUnits(_ units: UInt64) -> String {
        if units >= 1_000_000 {
            return String(format: "%.2fM", Double(units) / 1_000_000.0)
        } else if units >= 1_000 {
            return String(format: "%.0fk", Double(units) / 1_000.0)
        }
        return "\(units)"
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
