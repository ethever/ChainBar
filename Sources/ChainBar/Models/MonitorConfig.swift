import Foundation

enum TemplateKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case aeroRewards = "aero_rewards"
    case tokenBalance = "token_balance"
    case customEthCall = "custom_eth_call"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aeroRewards:
            return "Aero 流动性奖励"
        case .tokenBalance:
            return "ETH / ERC-20 余额"
        case .customEthCall:
            return "自定义合约只读调用"
        }
    }

    var subtitle: String {
        switch self {
        case .aeroRewards:
            return "通过 Multicall3 直连节点监控 Aero / Aerodrome 质押奖励与链上池价"
        case .tokenBalance:
            return "直连节点监控任意 EVM 地址的原生币或 ERC-20 余额"
        case .customEthCall:
            return "通过函数签名或 Selector 直接读取任意合约 uint256 数值"
        }
    }

    var systemImage: String {
        switch self {
        case .aeroRewards:
            return "sparkles"
        case .tokenBalance:
            return "dollarsign.circle"
        case .customEthCall:
            return "terminal"
        }
    }
}

// MARK: - Multi-RPC Pool & Routing Strategy

struct RPCEndpoint: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var label: String
    var url: String
    var enabled: Bool

    init(id: UUID = UUID(), label: String = "", url: String, enabled: Bool = true) {
        self.id = id
        self.label = label
        self.url = url
        self.enabled = enabled
    }

    var displayLabel: String {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !l.isEmpty { return l }
        if let host = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host {
            return host
        }
        return url
    }
}

enum RPCRoutingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fastestKOfN = "fastest_k_of_n"
    case raceAll = "race_all"
    case sequentialFailover = "failover"
    case randomSingle = "random_single"
    case roundRobin = "round_robin"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fastestKOfN: return "随机并发 K 个取最快（K / N）"
        case .raceAll: return "全部并发竞速取最快"
        case .sequentialFailover: return "顺序主备故障转移"
        case .randomSingle: return "随机选 1 个（失败回退）"
        case .roundRobin: return "轮询负载均衡"
        }
    }

    var shortName: String {
        switch self {
        case .fastestKOfN: return "随机竞速"
        case .raceAll: return "全节点竞速"
        case .sequentialFailover: return "顺序主备"
        case .randomSingle: return "随机单节点"
        case .roundRobin: return "轮询"
        }
    }
}

struct RPCPoolConfig: Codable, Equatable, Sendable {
    var endpoints: [RPCEndpoint]
    var routingMode: RPCRoutingMode
    /// 仅 fastestKOfN 模式生效：每次从启用的 N 个节点中随机抽取 K 个并发竞速
    var sampleCount: Int
    /// 只接受 blockNumber > 本地已记录最大区块号的返回（本地无记录时为 0，防止快但卡块的节点抢占竞速）
    var requireMonotonicBlock: Bool
    /// 单节点请求超时（秒）
    var requestTimeoutSeconds: Int

    init(
        endpoints: [RPCEndpoint],
        routingMode: RPCRoutingMode = .fastestKOfN,
        sampleCount: Int = 2,
        requireMonotonicBlock: Bool = true,
        requestTimeoutSeconds: Int = 8
    ) {
        self.endpoints = endpoints
        self.routingMode = routingMode
        self.sampleCount = sampleCount
        self.requireMonotonicBlock = requireMonotonicBlock
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    var enabledEndpoints: [RPCEndpoint] {
        endpoints.filter { $0.enabled && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var primaryDisplayURL: String {
        enabledEndpoints.first?.url ?? endpoints.first?.url ?? ""
    }

    var cacheIdentity: String {
        enabledEndpoints
            .map { $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .sorted()
            .joined(separator: ",")
    }

    var modeSummary: String {
        let n = enabledEndpoints.count
        switch routingMode {
        case .fastestKOfN:
            let k = max(1, min(sampleCount, max(1, n)))
            return "随机 \(k)/\(max(1, n)) 取最快"
        case .raceAll:
            return "全部 \(max(1, n)) 节点竞速"
        case .sequentialFailover:
            return "顺序主备 (\(max(1, n)) 节点)"
        case .randomSingle:
            return "随机单选 (\(max(1, n)) 节点)"
        case .roundRobin:
            return "轮询 (\(max(1, n)) 节点)"
        }
    }

    static func defaultEthereum() -> RPCPoolConfig {
        RPCPoolConfig(
            endpoints: [
                RPCEndpoint(label: "PublicNode ETH", url: "https://ethereum-rpc.publicnode.com", enabled: true),
                RPCEndpoint(label: "LlamaRPC ETH", url: "https://eth.llamarpc.com", enabled: true)
            ],
            routingMode: .fastestKOfN,
            sampleCount: 2,
            requireMonotonicBlock: true,
            requestTimeoutSeconds: 8
        )
    }

    static func defaultBase() -> RPCPoolConfig {
        RPCPoolConfig(
            endpoints: [
                RPCEndpoint(label: "Base 官方", url: "https://mainnet.base.org", enabled: true),
                RPCEndpoint(label: "Base PublicNode", url: "https://base-rpc.publicnode.com", enabled: true)
            ],
            routingMode: .fastestKOfN,
            sampleCount: 2,
            requireMonotonicBlock: true,
            requestTimeoutSeconds: 8
        )
    }
}

enum AeroNetworkPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case ethereumMainnet = "ethereum"
    case baseMainnet = "base"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ethereumMainnet: return "Ethereum Mainnet (Aero)"
        case .baseMainnet: return "Base Mainnet (Aerodrome)"
        case .custom: return "自定义合约"
        }
    }

    var defaultRPCURL: String {
        switch self {
        case .ethereumMainnet: return "https://ethereum-rpc.publicnode.com"
        case .baseMainnet: return "https://mainnet.base.org"
        case .custom: return "http://127.0.0.1:8545"
        }
    }

    var defaultCLFactory: String {
        switch self {
        case .ethereumMainnet: return "0xF4Fd2E6c5B60c5b365cd1B96DD6245E6D60414c2"
        case .baseMainnet: return "0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A"
        case .custom: return "0xF4Fd2E6c5B60c5b365cd1B96DD6245E6D60414c2"
        }
    }

    var defaultPositionManager: String {
        switch self {
        case .ethereumMainnet: return "0x4857DB576eE0e45F10525eC59527BfD10beeC60b"
        case .baseMainnet: return "0x827922686190790b37229fd06084350E74485b72"
        case .custom: return "0x4857DB576eE0e45F10525eC59527BfD10beeC60b"
        }
    }

    var defaultPricePool: OnChainPricePoolConfig {
        switch self {
        case .ethereumMainnet, .custom:
            return .ethereumUniswapV4xAeroUSDC()
        case .baseMainnet:
            return .baseAerodromeAeroUSDC()
        }
    }
}

enum PricePoolType: String, Codable, CaseIterable, Identifiable, Sendable {
    case uniswapV4 = "uniswap_v4"
    case uniswapV3OrCL = "uniswap_v3_cl"
    case uniswapV2 = "uniswap_v2"
    case disabled = "disabled"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .uniswapV4: return "Uniswap V4 池 (StateView.getSlot0)"
        case .uniswapV3OrCL: return "Uniswap V3 / Aero CL 池 (slot0)"
        case .uniswapV2: return "Uniswap V2 / Aero V2 池 (getReserves)"
        case .disabled: return "关闭美元计价（仅显示代币数量）"
        }
    }
}

struct OnChainPricePoolConfig: Codable, Equatable, Sendable {
    var poolType: PricePoolType
    var label: String
    var poolOrStateViewAddress: String
    var v4PoolID: String
    var quoteSymbol: String
    var baseIsToken0: Bool
    var baseDecimals: Int
    var quoteDecimals: Int

    static func ethereumUniswapV4xAeroUSDC() -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV4,
            label: "Uniswap V4 · xAERO / USDC",
            poolOrStateViewAddress: "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227",
            v4PoolID: "0x09289be6aecf0391b22d9b1af27db7b29996cb27f7a296c0d01b2fdb148b58a0",
            quoteSymbol: "USDC",
            baseIsToken0: true,
            baseDecimals: 18,
            quoteDecimals: 6
        )
    }

    static func ethereumAeroCLxAeroUSDT() -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV3OrCL,
            label: "Aero CL · xAERO / USDT",
            poolOrStateViewAddress: "0x1B52525dAcf77F48AAeAB765EEe85757d55cCd32",
            v4PoolID: "",
            quoteSymbol: "USDT",
            baseIsToken0: true,
            baseDecimals: 18,
            quoteDecimals: 6
        )
    }

    static func baseAerodromeAeroUSDC() -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV2,
            label: "Aerodrome V2 · AERO / USDC",
            poolOrStateViewAddress: "0x6cDcb1C4A4D1C3C6d054b27AC5B77e89eAFb971d",
            v4PoolID: "",
            quoteSymbol: "USDC",
            baseIsToken0: false,
            baseDecimals: 18,
            quoteDecimals: 6
        )
    }

    static func ethereumAeroUSDCWETH() -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV3OrCL,
            label: "Aero CL · USDC / WETH",
            poolOrStateViewAddress: "0xd661623947EF2Ead12D577b47021C167d163B0c5",
            v4PoolID: "",
            quoteSymbol: "USDC",
            baseIsToken0: false,
            baseDecimals: 18,
            quoteDecimals: 6
        )
    }

    var shortIdentifier: String {
        switch poolType {
        case .uniswapV4:
            return NumberFormatterUtil.shortAddress(v4PoolID)
        case .uniswapV3OrCL, .uniswapV2:
            return NumberFormatterUtil.shortAddress(poolOrStateViewAddress)
        case .disabled:
            return "未启用"
        }
    }

    var fullIdentifier: String {
        switch poolType {
        case .uniswapV4:
            return v4PoolID
        case .uniswapV3OrCL, .uniswapV2:
            return poolOrStateViewAddress
        case .disabled:
            return ""
        }
    }
}

// MARK: - Rich Composable Status Bar Display Options

enum StatusBarIconMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case always = "always"
    case warningsOnly = "warnings_only"
    case hidden = "hidden"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .always: return "始终显示图标"
        case .warningsOnly: return "仅异常 / 超区间时显示"
        case .hidden: return "完全隐藏图标"
        }
    }
}

enum StatusBarIconStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case templateDefault = "template"
    case sparkles = "sparkles"
    case circle = "circle.fill"
    case diamond = "diamond.fill"
    case bolt = "bolt.fill"
    case chart = "chart.line.uptrend.xyaxis"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .templateDefault: return "跟随模板默认"
        case .sparkles: return "星芒 (Sparkles)"
        case .circle: return "圆点"
        case .diamond: return "菱形"
        case .bolt: return "闪电"
        case .chart: return "趋势折线"
        }
    }

    func sfSymbol(for template: TemplateKind) -> String {
        switch self {
        case .templateDefault: return template.systemImage
        default: return rawValue
        }
    }
}

enum StatusBarValueOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    case tokenFirst = "token_first"
    case usdFirst = "usd_first"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .tokenFirst: return "代币在前（22.47 · $8.21）"
        case .usdFirst: return "美元在前（$8.21 · 22.47）"
        }
    }
}

enum StatusBarSeparator: String, Codable, CaseIterable, Identifiable, Sendable {
    case dot = "dot"
    case slash = "slash"
    case parentheses = "parens"
    case space = "space"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dot: return "中点（ · ）"
        case .slash: return "斜杠（ / ）"
        case .parentheses: return "括号（ (...) ）"
        case .space: return "空格"
        }
    }
}

enum StatusBarLayoutMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case singleLine = "single_line"
    case stackedEqual = "stacked_equal"
    case stackedLabelValue = "stacked_label_value"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .singleLine: return "单行"
        case .stackedEqual: return "双层等大（上下两行 · 极省宽）"
        case .stackedLabelValue: return "双层主次（上小下大 · 标签+数值）"
        }
    }

    var shortName: String {
        switch self {
        case .singleLine: return "单行"
        case .stackedEqual: return "双层等大"
        case .stackedLabelValue: return "双层主次"
        }
    }
}

enum StatusBarStackedAlignment: String, Codable, CaseIterable, Identifiable, Sendable {
    case center = "center"
    case trailing = "trailing"
    case leading = "leading"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .center: return "居中"
        case .trailing: return "右对齐"
        case .leading: return "左对齐"
        }
    }
}

struct StatusBarRenderedContent: Equatable, Sendable {
    let layoutMode: StatusBarLayoutMode
    let topLine: String
    let bottomLine: String?

    var isStacked: Bool {
        layoutMode != .singleLine && bottomLine != nil
    }

    var plainText: String {
        if let bottomLine, !bottomLine.isEmpty {
            return topLine.isEmpty ? bottomLine : "\(topLine) / \(bottomLine)"
        }
        return topLine
    }
}

struct StatusBarDisplayOptions: Codable, Equatable, Sendable {
    var layoutMode: StatusBarLayoutMode = .singleLine
    var compactFont: Bool = false
    var stackedAlignment: StatusBarStackedAlignment = .center

    var iconMode: StatusBarIconMode = .always
    var iconStyle: StatusBarIconStyle = .templateDefault
    var prefix: String = ""

    var showTokenAmount: Bool = true
    var tokenDecimals: Int = 2
    var showTokenSymbol: Bool = true

    var showUSDValue: Bool = true
    var showDollarSign: Bool = true
    var usdDecimals: Int = 2

    var valueOrder: StatusBarValueOrder = .tokenFirst
    var separator: StatusBarSeparator = .dot

    var showDailyRate: Bool = false
    var showAPR: Bool = false
    var showAddressInPopover: Bool = false
    var showPositionID: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layoutMode = try c.decodeIfPresent(StatusBarLayoutMode.self, forKey: .layoutMode) ?? .singleLine
        compactFont = try c.decodeIfPresent(Bool.self, forKey: .compactFont) ?? false
        stackedAlignment = try c.decodeIfPresent(StatusBarStackedAlignment.self, forKey: .stackedAlignment) ?? .center
        iconMode = try c.decodeIfPresent(StatusBarIconMode.self, forKey: .iconMode) ?? .always
        iconStyle = try c.decodeIfPresent(StatusBarIconStyle.self, forKey: .iconStyle) ?? .templateDefault
        prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? ""
        showTokenAmount = try c.decodeIfPresent(Bool.self, forKey: .showTokenAmount) ?? true
        tokenDecimals = try c.decodeIfPresent(Int.self, forKey: .tokenDecimals) ?? 2
        showTokenSymbol = try c.decodeIfPresent(Bool.self, forKey: .showTokenSymbol) ?? true
        showUSDValue = try c.decodeIfPresent(Bool.self, forKey: .showUSDValue) ?? true
        showDollarSign = try c.decodeIfPresent(Bool.self, forKey: .showDollarSign) ?? true
        usdDecimals = try c.decodeIfPresent(Int.self, forKey: .usdDecimals) ?? 2
        valueOrder = try c.decodeIfPresent(StatusBarValueOrder.self, forKey: .valueOrder) ?? .tokenFirst
        separator = try c.decodeIfPresent(StatusBarSeparator.self, forKey: .separator) ?? .dot
        showDailyRate = try c.decodeIfPresent(Bool.self, forKey: .showDailyRate) ?? false
        showAPR = try c.decodeIfPresent(Bool.self, forKey: .showAPR) ?? false
        showAddressInPopover = try c.decodeIfPresent(Bool.self, forKey: .showAddressInPopover) ?? false
        showPositionID = try c.decodeIfPresent(Bool.self, forKey: .showPositionID) ?? false
    }

    static func presetStandard() -> StatusBarDisplayOptions {
        StatusBarDisplayOptions()
    }

    static func presetStackedCompact() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .stackedEqual
        o.compactFont = true
        o.stackedAlignment = .trailing
        o.iconMode = .warningsOnly
        o.showTokenSymbol = false
        o.showDollarSign = false
        o.tokenDecimals = 2
        o.usdDecimals = 1
        return o
    }

    static func presetStackedLabelValue() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .stackedLabelValue
        o.compactFont = false
        o.stackedAlignment = .center
        o.iconMode = .warningsOnly
        o.showTokenSymbol = true
        o.showUSDValue = false
        o.tokenDecimals = 2
        return o
    }

    static func presetCompactDual() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .singleLine
        o.compactFont = true
        o.iconMode = .warningsOnly
        o.showTokenSymbol = false
        o.tokenDecimals = 2
        o.usdDecimals = 2
        return o
    }

    static func presetPureNumber() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .singleLine
        o.compactFont = true
        o.iconMode = .hidden
        o.showTokenAmount = true
        o.showTokenSymbol = false
        o.showUSDValue = false
        o.tokenDecimals = 2
        return o
    }

    static func presetUSDOnly() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .singleLine
        o.compactFont = true
        o.iconMode = .hidden
        o.showTokenAmount = false
        o.showTokenSymbol = false
        o.showUSDValue = true
        o.usdDecimals = 2
        return o
    }

    private func formattedTokenNumber(_ amount: Double) -> String {
        if tokenDecimals >= 0 {
            return String(format: "%.\(min(6, tokenDecimals))f", amount)
        }
        return NumberFormatterUtil.formatCompactToken(amount)
    }

    private func formattedUSDNumber(_ usd: Double) -> String {
        let num: String
        if usdDecimals >= 0 {
            num = String(format: "%.\(min(4, usdDecimals))f", usd)
        } else {
            let s = NumberFormatterUtil.formatUSD(usd)
            num = s.hasPrefix("$") ? String(s.dropFirst()) : s
        }
        return showDollarSign ? "$\(num)" : num
    }

    func renderContent(
        amount: Double?,
        symbol: String?,
        usd: Double?,
        dailyAmount: Double? = nil,
        aprPercent: Double? = nil
    ) -> StatusBarRenderedContent {
        if layoutMode == .singleLine {
            return StatusBarRenderedContent(
                layoutMode: .singleLine,
                topLine: format(amount: amount, symbol: symbol, usd: usd, dailyAmount: dailyAmount, aprPercent: aprPercent),
                bottomLine: nil
            )
        }

        let sym = (symbol ?? "").trimmingCharacters(in: .whitespaces)
        let pfx = prefix.trimmingCharacters(in: .whitespaces)

        let rawTokenNum = (showTokenAmount && amount != nil) ? formattedTokenNumber(amount!) : nil
        let tokenWithSym: String? = {
            guard let num = rawTokenNum else { return nil }
            if showTokenSymbol && !sym.isEmpty {
                return "\(num) \(sym)"
            }
            return num
        }()

        let rawUSD = (showUSDValue && usd != nil) ? formattedUSDNumber(usd!) : nil

        var extraParts: [String] = []
        if showDailyRate, let dailyAmount, dailyAmount > 0 {
            extraParts.append("+\(NumberFormatterUtil.formatToken(dailyAmount, maxDecimals: 1))/d")
        }
        if showAPR, let aprPercent, aprPercent > 0 {
            extraParts.append(String(format: "%.1f%%", aprPercent))
        }
        let extraText = extraParts.isEmpty ? nil : extraParts.joined(separator: " ")

        func joinWithPrefix(_ s: String) -> String {
            pfx.isEmpty ? s : "\(pfx) \(s)"
        }

        switch layoutMode {
        case .singleLine:
            return StatusBarRenderedContent(
                layoutMode: .singleLine,
                topLine: format(amount: amount, symbol: symbol, usd: usd, dailyAmount: dailyAmount, aprPercent: aprPercent),
                bottomLine: nil
            )

        case .stackedEqual:
            if let t = tokenWithSym, let u = rawUSD {
                let topBase = (valueOrder == .tokenFirst) ? t : u
                let botBase = (valueOrder == .tokenFirst) ? u : t
                let top = joinWithPrefix(topBase)
                let bot = extraText.map { "\(botBase) \($0)" } ?? botBase
                return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: top, bottomLine: bot)
            }
            if let t = tokenWithSym, let num = rawTokenNum {
                if let ext = extraText {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: joinWithPrefix(t), bottomLine: ext)
                }
                if !pfx.isEmpty {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: pfx, bottomLine: t)
                }
                if showTokenSymbol && !sym.isEmpty {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: sym, bottomLine: num)
                }
                return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: num, bottomLine: nil)
            }
            if let u = rawUSD {
                if let ext = extraText {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: joinWithPrefix(u), bottomLine: ext)
                }
                if !pfx.isEmpty {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: pfx, bottomLine: u)
                }
                if showTokenSymbol && !sym.isEmpty {
                    return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: sym, bottomLine: u)
                }
                return StatusBarRenderedContent(layoutMode: .stackedEqual, topLine: u, bottomLine: nil)
            }
            return StatusBarRenderedContent(
                layoutMode: .stackedEqual,
                topLine: format(amount: amount, symbol: symbol, usd: usd, dailyAmount: dailyAmount, aprPercent: aprPercent),
                bottomLine: nil
            )

        case .stackedLabelValue:
            // Top = micro label/context, Bottom = bold hero value (CPU / 47% style)
            if !pfx.isEmpty {
                let mainVal: String?
                if let t = tokenWithSym, let u = rawUSD {
                    mainVal = (valueOrder == .tokenFirst) ? t : u
                } else {
                    mainVal = tokenWithSym ?? rawUSD ?? extraText
                }
                if let mainVal {
                    return StatusBarRenderedContent(layoutMode: .stackedLabelValue, topLine: pfx, bottomLine: mainVal)
                }
            }
            if let num = rawTokenNum, let u = rawUSD {
                if valueOrder == .tokenFirst {
                    // Bold token on bottom, micro USD (or symbol + USD) on top
                    let topLabel: String
                    if let ext = extraText {
                        topLabel = "\(u) \(ext)"
                    } else if showTokenSymbol && !sym.isEmpty {
                        topLabel = "\(sym) · \(u)"
                    } else {
                        topLabel = u
                    }
                    return StatusBarRenderedContent(layoutMode: .stackedLabelValue, topLine: topLabel, bottomLine: num)
                } else {
                    // Bold USD on bottom, micro token (or symbol) on top
                    let topLabel: String
                    if let ext = extraText {
                        topLabel = "\(num) \(ext)"
                    } else if showTokenSymbol && !sym.isEmpty {
                        topLabel = "\(num) \(sym)"
                    } else {
                        topLabel = num
                    }
                    return StatusBarRenderedContent(layoutMode: .stackedLabelValue, topLine: topLabel, bottomLine: u)
                }
            }
            if let num = rawTokenNum {
                let topLabel = extraText ?? (showTokenSymbol && !sym.isEmpty ? sym : (!sym.isEmpty ? sym : "BAL"))
                return StatusBarRenderedContent(layoutMode: .stackedLabelValue, topLine: topLabel, bottomLine: num)
            }
            if let u = rawUSD {
                let topLabel = extraText ?? (!sym.isEmpty ? sym : "USD")
                return StatusBarRenderedContent(layoutMode: .stackedLabelValue, topLine: topLabel, bottomLine: u)
            }
            return StatusBarRenderedContent(
                layoutMode: .stackedLabelValue,
                topLine: format(amount: amount, symbol: symbol, usd: usd, dailyAmount: dailyAmount, aprPercent: aprPercent),
                bottomLine: nil
            )
        }
    }

    func format(
        amount: Double?,
        symbol: String?,
        usd: Double?,
        dailyAmount: Double? = nil,
        aprPercent: Double? = nil
    ) -> String {
        let sym = (symbol ?? "").trimmingCharacters(in: .whitespaces)

        var tokenSegment: String? = nil
        if showTokenAmount, let amount {
            let numStr = formattedTokenNumber(amount)
            if showTokenSymbol && !sym.isEmpty {
                tokenSegment = compactFont ? "\(numStr)\(sym)" : "\(numStr) \(sym)"
            } else {
                tokenSegment = numStr
            }
        } else if !showTokenAmount && showTokenSymbol && !sym.isEmpty && !showUSDValue {
            tokenSegment = sym
        }

        var usdSegment: String? = nil
        if showUSDValue, let usd {
            let baseUSD = formattedUSDNumber(usd)
            if !showTokenAmount && showTokenSymbol && !sym.isEmpty {
                usdSegment = "\(baseUSD) \(sym)"
            } else {
                usdSegment = baseUSD
            }
        }

        var mainPart: String? = nil
        switch (tokenSegment, usdSegment) {
        case let (t?, u?):
            let first = (valueOrder == .tokenFirst) ? t : u
            let second = (valueOrder == .tokenFirst) ? u : t
            switch separator {
            case .dot: mainPart = compactFont ? "\(first)·\(second)" : "\(first) · \(second)"
            case .slash: mainPart = compactFont ? "\(first)/\(second)" : "\(first) / \(second)"
            case .parentheses: mainPart = compactFont ? "\(first)(\(second))" : "\(first) (\(second))"
            case .space: mainPart = "\(first) \(second)"
            }
        case let (t?, nil):
            mainPart = t
        case let (nil, u?):
            mainPart = u
        case (nil, nil):
            mainPart = nil
        }

        var extras: [String] = []
        if let mainPart, !mainPart.isEmpty {
            extras.append(mainPart)
        }
        if showDailyRate, let dailyAmount, dailyAmount > 0 {
            extras.append("+\(NumberFormatterUtil.formatToken(dailyAmount, maxDecimals: 1))/d")
        }
        if showAPR, let aprPercent, aprPercent > 0 {
            extras.append(String(format: "%.1f%%", aprPercent))
        }

        let body = extras.joined(separator: compactFont ? "·" : " · ")
        let pfx = prefix.trimmingCharacters(in: .whitespaces)

        if !pfx.isEmpty && !body.isEmpty {
            return "\(pfx) \(body)"
        } else if !body.isEmpty {
            return body
        } else if !pfx.isEmpty {
            return pfx
        } else {
            return iconMode == .hidden ? "•" : ""
        }
    }
}

struct AeroTemplateOptions: Codable, Equatable, Sendable {
    var networkPreset: AeroNetworkPreset = .ethereumMainnet
    var clFactoryAddress: String = AeroNetworkPreset.ethereumMainnet.defaultCLFactory
    var positionManagerAddress: String = AeroNetworkPreset.ethereumMainnet.defaultPositionManager
    var rewardSymbol: String = "AERO"
    var specificGaugeAddress: String = ""
    var pricePool: OnChainPricePoolConfig = .ethereumUniswapV4xAeroUSDC()
}

struct TokenBalanceOptions: Codable, Equatable, Sendable {
    var tokenContractAddress: String = ""
    var customSymbol: String = ""
    var pricePool: OnChainPricePoolConfig = .ethereumAeroUSDCWETH()
}

struct CustomCallOptions: Codable, Equatable, Sendable {
    var contractAddress: String = ""
    var functionSignature: String = "earned(address)"
    var passAccountAsFirstArg: Bool = true
    var decimals: Int = 18
    var unitLabel: String = "TOKEN"
}

struct MonitorItemConfig: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var kind: TemplateKind
    var rpcPool: RPCPoolConfig
    var multicall3Address: String
    var accountAddress: String
    var refreshIntervalSeconds: Int
    var statusBarDisplay: StatusBarDisplayOptions

    var aeroOptions: AeroTemplateOptions
    var tokenBalanceOptions: TokenBalanceOptions
    var customCallOptions: CustomCallOptions

    static let canonicalMulticall3 = "0xcA11bde05977b3631167028862bE2a173976CA11"

    enum CodingKeys: String, CodingKey {
        case id, name, kind, rpcPool, multicall3Address, accountAddress
        case refreshIntervalSeconds, statusBarDisplay
        case rpcURL, statusBarFormat, statusBarPrefix // Backward-compatible legacy migration keys
        case aeroOptions, tokenBalanceOptions, customCallOptions
    }

    init(
        id: UUID,
        name: String,
        kind: TemplateKind,
        rpcPool: RPCPoolConfig,
        multicall3Address: String,
        accountAddress: String,
        refreshIntervalSeconds: Int,
        statusBarDisplay: StatusBarDisplayOptions,
        aeroOptions: AeroTemplateOptions,
        tokenBalanceOptions: TokenBalanceOptions,
        customCallOptions: CustomCallOptions
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.rpcPool = rpcPool
        self.multicall3Address = multicall3Address
        self.accountAddress = accountAddress
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.statusBarDisplay = statusBarDisplay
        self.aeroOptions = aeroOptions
        self.tokenBalanceOptions = tokenBalanceOptions
        self.customCallOptions = customCallOptions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(TemplateKind.self, forKey: .kind)

        if let pool = try? c.decode(RPCPoolConfig.self, forKey: .rpcPool), !pool.endpoints.isEmpty {
            rpcPool = pool
        } else if let legacyURL = try? c.decode(String.self, forKey: .rpcURL), !legacyURL.isEmpty {
            rpcPool = RPCPoolConfig(
                endpoints: [RPCEndpoint(label: "主节点", url: legacyURL, enabled: true)],
                routingMode: .fastestKOfN,
                sampleCount: 2,
                requireMonotonicBlock: true,
                requestTimeoutSeconds: 8
            )
        } else {
            rpcPool = .defaultEthereum()
        }

        multicall3Address = (try? c.decode(String.self, forKey: .multicall3Address)) ?? Self.canonicalMulticall3
        accountAddress = try c.decode(String.self, forKey: .accountAddress)
        refreshIntervalSeconds = (try? c.decode(Int.self, forKey: .refreshIntervalSeconds)) ?? 15

        if let display = try? c.decode(StatusBarDisplayOptions.self, forKey: .statusBarDisplay) {
            statusBarDisplay = display
        } else {
            var migrated = StatusBarDisplayOptions()
            if let oldPrefix = try? c.decode(String.self, forKey: .statusBarPrefix) {
                migrated.prefix = oldPrefix
            }
            if let oldFmt = try? c.decode(String.self, forKey: .statusBarFormat) {
                if oldFmt == "amount_only" {
                    migrated.showUSDValue = false
                } else if oldFmt == "usd_only" {
                    migrated.showTokenAmount = false
                }
            }
            statusBarDisplay = migrated
        }

        aeroOptions = (try? c.decode(AeroTemplateOptions.self, forKey: .aeroOptions)) ?? AeroTemplateOptions()
        tokenBalanceOptions = (try? c.decode(TokenBalanceOptions.self, forKey: .tokenBalanceOptions)) ?? TokenBalanceOptions()
        customCallOptions = (try? c.decode(CustomCallOptions.self, forKey: .customCallOptions)) ?? CustomCallOptions()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(rpcPool, forKey: .rpcPool)
        try c.encode(multicall3Address, forKey: .multicall3Address)
        try c.encode(accountAddress, forKey: .accountAddress)
        try c.encode(refreshIntervalSeconds, forKey: .refreshIntervalSeconds)
        try c.encode(statusBarDisplay, forKey: .statusBarDisplay)
        try c.encode(aeroOptions, forKey: .aeroOptions)
        try c.encode(tokenBalanceOptions, forKey: .tokenBalanceOptions)
        try c.encode(customCallOptions, forKey: .customCallOptions)
    }

    static func defaultAeroEthereum() -> MonitorItemConfig {
        MonitorItemConfig(
            id: UUID(),
            name: "Aero 收益 (Ethereum)",
            kind: .aeroRewards,
            rpcPool: .defaultEthereum(),
            multicall3Address: canonicalMulticall3,
            accountAddress: "",
            refreshIntervalSeconds: 15,
            statusBarDisplay: .presetStandard(),
            aeroOptions: AeroTemplateOptions(),
            tokenBalanceOptions: TokenBalanceOptions(),
            customCallOptions: CustomCallOptions()
        )
    }

    static func fromTemplate(_ kind: TemplateKind) -> MonitorItemConfig {
        switch kind {
        case .aeroRewards:
            return defaultAeroEthereum()
        case .tokenBalance:
            return MonitorItemConfig(
                id: UUID(),
                name: "ETH 余额",
                kind: .tokenBalance,
                rpcPool: .defaultEthereum(),
                multicall3Address: canonicalMulticall3,
                accountAddress: "",
                refreshIntervalSeconds: 30,
                statusBarDisplay: .presetStandard(),
                aeroOptions: AeroTemplateOptions(),
                tokenBalanceOptions: TokenBalanceOptions(),
                customCallOptions: CustomCallOptions()
            )
        case .customEthCall:
            var disp = StatusBarDisplayOptions()
            disp.showUSDValue = false
            return MonitorItemConfig(
                id: UUID(),
                name: "自定义链上指标",
                kind: .customEthCall,
                rpcPool: .defaultEthereum(),
                multicall3Address: canonicalMulticall3,
                accountAddress: "",
                refreshIntervalSeconds: 30,
                statusBarDisplay: disp,
                aeroOptions: AeroTemplateOptions(),
                tokenBalanceOptions: TokenBalanceOptions(),
                customCallOptions: CustomCallOptions()
            )
        }
    }

    var revertFinanceURL: URL? {
        let trimmed = accountAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("0x"), trimmed.count == 42 else { return nil }
        return URL(string: "https://revert.finance/#/account/\(trimmed)")
    }
}

struct AppConfig: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var monitors: [MonitorItemConfig]
    var activeMonitorID: UUID

    static let currentSchemaVersion = 2

    static func initialDefault() -> AppConfig {
        let first = MonitorItemConfig.defaultAeroEthereum()
        return AppConfig(
            schemaVersion: currentSchemaVersion,
            monitors: [first],
            activeMonitorID: first.id
        )
    }

    var activeMonitor: MonitorItemConfig {
        if let match = monitors.first(where: { $0.id == activeMonitorID }) {
            return match
        }
        return monitors.first ?? MonitorItemConfig.defaultAeroEthereum()
    }
}
