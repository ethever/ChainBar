import Foundation

enum EVMAddressValidator {
    static func isValid(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: Substring
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            body = trimmed.dropFirst(2)
        } else {
            body = trimmed[...]
        }
        return body.count == 40 && body.allSatisfy(\.isHexDigit)
    }
}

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
                RPCEndpoint(label: "Base PublicNode", url: "https://base-rpc.publicnode.com", enabled: true),
                RPCEndpoint(label: "Base 官方", url: "https://mainnet.base.org", enabled: true),
                RPCEndpoint(label: "Base DRPC", url: "https://base.drpc.org", enabled: true)
            ],
            routingMode: .fastestKOfN,
            sampleCount: 2,
            requireMonotonicBlock: true,
            requestTimeoutSeconds: 12
        )
    }
}

enum AeroNetworkPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case ethereumMainnet = "ethereum"
    case baseMainnet = "base"
    case baseAerodromeLegacy = "base_aerodrome_legacy"
    case custom = "custom"

    static let baseAeroCLFactory = "0x9cb220581b91b0c83223012fe69688b92ad07a76"
    static let baseAeroPositionManager = "0x4857DB576eE0e45F10525eC59527BfD10beeC60b"
    static let baseLegacyCLFactory = "0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A"
    static let baseLegacyPositionManager = "0x827922686190790b37229fd06084350E74485b72"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ethereumMainnet: return "Ethereum Mainnet (Aero)"
        case .baseMainnet: return "Base Mainnet (Aero)"
        case .baseAerodromeLegacy: return "Base Mainnet (Aerodrome 旧版)"
        case .custom: return "自定义合约"
        }
    }

    var defaultRPCURL: String {
        switch self {
        case .ethereumMainnet: return "https://ethereum-rpc.publicnode.com"
        case .baseMainnet, .baseAerodromeLegacy: return "https://base-rpc.publicnode.com"
        case .custom: return "http://127.0.0.1:8545"
        }
    }

    var defaultCLFactory: String {
        switch self {
        case .ethereumMainnet: return "0xF4Fd2E6c5B60c5b365cd1B96DD6245E6D60414c2"
        case .baseMainnet: return Self.baseAeroCLFactory
        case .baseAerodromeLegacy: return Self.baseLegacyCLFactory
        case .custom: return "0xF4Fd2E6c5B60c5b365cd1B96DD6245E6D60414c2"
        }
    }

    var defaultPositionManager: String {
        switch self {
        case .ethereumMainnet: return "0x4857DB576eE0e45F10525eC59527BfD10beeC60b"
        case .baseMainnet: return Self.baseAeroPositionManager
        case .baseAerodromeLegacy: return Self.baseLegacyPositionManager
        case .custom: return "0x4857DB576eE0e45F10525eC59527BfD10beeC60b"
        }
    }

    var shortBadge: String {
        switch self {
        case .ethereumMainnet: return "ETH"
        case .baseMainnet: return "Base"
        case .baseAerodromeLegacy: return "Base v1"
        case .custom: return "EVM"
        }
    }

    var defaultRPCPool: RPCPoolConfig {
        switch self {
        case .ethereumMainnet, .custom: return .defaultEthereum()
        case .baseMainnet, .baseAerodromeLegacy: return .defaultBase()
        }
    }

    var defaultPricePool: OnChainPricePoolConfig {
        switch self {
        case .ethereumMainnet, .custom:
            return .ethereumUniswapV4xAeroUSDC()
        case .baseMainnet, .baseAerodromeLegacy:
            return .baseAerodromeSlipstreamQuoterAeroUSDC(crossChain: false)
        }
    }
}

enum PricePoolType: String, Codable, CaseIterable, Identifiable, Sendable {
    case uniswapV4 = "uniswap_v4"
    case uniswapV3OrCL = "uniswap_v3_cl"
    case uniswapV2 = "uniswap_v2"
    case slipstreamQuoter = "slipstream_quoter"
    case aerodromeV2Quote = "aerodrome_v2_quote"
    case disabled = "disabled"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .uniswapV4: return "Uniswap V4 池 (StateView.getSlot0)"
        case .uniswapV3OrCL: return "Uniswap V3 / Aero CL 池 (slot0)"
        case .uniswapV2: return "Uniswap V2 / Aero V2 池 (getReserves)"
        case .slipstreamQuoter: return "Aerodrome Slipstream QuoterV2 (真实 Swap 询价)"
        case .aerodromeV2Quote: return "Aerodrome V2 Pool (getAmountOut 询价)"
        case .disabled: return "关闭美元计价（仅显示代币数量）"
        }
    }

    var isQuoterMode: Bool {
        self == .slipstreamQuoter || self == .aerodromeV2Quote
    }
}

enum PriceQuoteInputMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fixedAmount = "fixed_amount"
    case actualBalance = "actual_balance"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fixedAmount: return "指定输入数量（如 1 AERO 单价）"
        case .actualBalance: return "按当前待领余额（真实卖出 N 枚滑点价）"
        }
    }

    var shortName: String {
        switch self {
        case .fixedAmount: return "固定输入"
        case .actualBalance: return "当前余额"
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

    /// 跨链独立节点取价（例如主监控在 Ethereum，但直连 Base 深度池读取 AERO 真实价格）
    var useIndependentRPC: Bool = false
    var customRPCPool: RPCPoolConfig? = nil
    var customMulticall3Address: String = MonitorItemConfig.canonicalMulticall3

    /// Quoter / Router 真实 Swap 模拟询价参数
    var quoteInputMode: PriceQuoteInputMode = .fixedAmount
    var quoteInputAmount: Double = 1.0
    var tokenInAddress: String = ""
    var tokenOutAddress: String = ""
    var quoterTickSpacing: Int = 100

    init(
        poolType: PricePoolType,
        label: String,
        poolOrStateViewAddress: String,
        v4PoolID: String,
        quoteSymbol: String,
        baseIsToken0: Bool,
        baseDecimals: Int,
        quoteDecimals: Int,
        useIndependentRPC: Bool = false,
        customRPCPool: RPCPoolConfig? = nil,
        customMulticall3Address: String = MonitorItemConfig.canonicalMulticall3,
        quoteInputMode: PriceQuoteInputMode = .fixedAmount,
        quoteInputAmount: Double = 1.0,
        tokenInAddress: String = "",
        tokenOutAddress: String = "",
        quoterTickSpacing: Int = 100
    ) {
        self.poolType = poolType
        self.label = label
        self.poolOrStateViewAddress = poolOrStateViewAddress
        self.v4PoolID = v4PoolID
        self.quoteSymbol = quoteSymbol
        self.baseIsToken0 = baseIsToken0
        self.baseDecimals = baseDecimals
        self.quoteDecimals = quoteDecimals
        self.useIndependentRPC = useIndependentRPC
        self.customRPCPool = customRPCPool
        self.customMulticall3Address = customMulticall3Address
        self.quoteInputMode = quoteInputMode
        self.quoteInputAmount = quoteInputAmount
        self.tokenInAddress = tokenInAddress
        self.tokenOutAddress = tokenOutAddress
        self.quoterTickSpacing = quoterTickSpacing
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        poolType = try c.decodeIfPresent(PricePoolType.self, forKey: .poolType) ?? .uniswapV4
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        poolOrStateViewAddress = try c.decodeIfPresent(String.self, forKey: .poolOrStateViewAddress) ?? ""
        v4PoolID = try c.decodeIfPresent(String.self, forKey: .v4PoolID) ?? ""
        quoteSymbol = try c.decodeIfPresent(String.self, forKey: .quoteSymbol) ?? "USDC"
        baseIsToken0 = try c.decodeIfPresent(Bool.self, forKey: .baseIsToken0) ?? true
        baseDecimals = try c.decodeIfPresent(Int.self, forKey: .baseDecimals) ?? 18
        quoteDecimals = try c.decodeIfPresent(Int.self, forKey: .quoteDecimals) ?? 6
        useIndependentRPC = try c.decodeIfPresent(Bool.self, forKey: .useIndependentRPC) ?? false
        customRPCPool = try c.decodeIfPresent(RPCPoolConfig.self, forKey: .customRPCPool)
        customMulticall3Address = try c.decodeIfPresent(String.self, forKey: .customMulticall3Address) ?? MonitorItemConfig.canonicalMulticall3
        quoteInputMode = try c.decodeIfPresent(PriceQuoteInputMode.self, forKey: .quoteInputMode) ?? .fixedAmount
        quoteInputAmount = try c.decodeIfPresent(Double.self, forKey: .quoteInputAmount) ?? 1.0
        tokenInAddress = try c.decodeIfPresent(String.self, forKey: .tokenInAddress) ?? ""
        tokenOutAddress = try c.decodeIfPresent(String.self, forKey: .tokenOutAddress) ?? ""
        quoterTickSpacing = try c.decodeIfPresent(Int.self, forKey: .quoterTickSpacing) ?? 100
    }

    static let baseAeroAddress = "0x940181a94A35A4569E4529A3CDfB74e38FD98631"
    static let baseUSDCAddress = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
    static let baseSlipstreamQuoterV2 = "0x254cF9E1E6e233aa1AC962CB9B05b2cfeAaE15b0"
    static let baseAerodromeCLAeroUSDC100 = "0xa4FDd479eda160671636e2eCF8f993Cbf86258a8"
    static let baseAerodromeV2AeroUSDC = "0x6cDcb1C4A4D1C3C6d054b27AC5B77e89eAFb971d"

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

    static func baseAerodromeSlipstreamQuoterAeroUSDC(
        tickSpacing: Int = 100,
        quoteInputAmount: Double = 1.0,
        crossChain: Bool = true
    ) -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .slipstreamQuoter,
            label: crossChain ? "Base QuoterV2 · AERO / USDC" : "Aerodrome QuoterV2 · AERO / USDC",
            poolOrStateViewAddress: baseSlipstreamQuoterV2,
            v4PoolID: "",
            quoteSymbol: "USDC",
            baseIsToken0: false,
            baseDecimals: 18,
            quoteDecimals: 6,
            useIndependentRPC: crossChain,
            customRPCPool: crossChain ? .defaultBase() : nil,
            customMulticall3Address: MonitorItemConfig.canonicalMulticall3,
            quoteInputMode: .fixedAmount,
            quoteInputAmount: quoteInputAmount,
            tokenInAddress: baseAeroAddress,
            tokenOutAddress: baseUSDCAddress,
            quoterTickSpacing: tickSpacing
        )
    }

    static func baseAerodromeCLSpotAeroUSDC(crossChain: Bool = true) -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV3OrCL,
            label: crossChain ? "Base Aerodrome CL · AERO / USDC" : "Aerodrome CL · AERO / USDC",
            poolOrStateViewAddress: baseAerodromeCLAeroUSDC100,
            v4PoolID: "",
            quoteSymbol: "USDC",
            baseIsToken0: false,
            baseDecimals: 18,
            quoteDecimals: 6,
            useIndependentRPC: crossChain,
            customRPCPool: crossChain ? .defaultBase() : nil,
            customMulticall3Address: MonitorItemConfig.canonicalMulticall3
        )
    }

    static func baseAerodromeV2QuoteAeroUSDC(
        quoteInputAmount: Double = 1.0,
        crossChain: Bool = true
    ) -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .aerodromeV2Quote,
            label: crossChain ? "Base V2 Quote · AERO / USDC" : "Aerodrome V2 Quote · AERO / USDC",
            poolOrStateViewAddress: baseAerodromeV2AeroUSDC,
            v4PoolID: "",
            quoteSymbol: "USDC",
            baseIsToken0: false,
            baseDecimals: 18,
            quoteDecimals: 6,
            useIndependentRPC: crossChain,
            customRPCPool: crossChain ? .defaultBase() : nil,
            customMulticall3Address: MonitorItemConfig.canonicalMulticall3,
            quoteInputMode: .fixedAmount,
            quoteInputAmount: quoteInputAmount,
            tokenInAddress: baseAeroAddress,
            tokenOutAddress: baseUSDCAddress,
            quoterTickSpacing: 0
        )
    }

    static func baseAerodromeAeroUSDC() -> OnChainPricePoolConfig {
        OnChainPricePoolConfig(
            poolType: .uniswapV2,
            label: "Aerodrome V2 · AERO / USDC",
            poolOrStateViewAddress: baseAerodromeV2AeroUSDC,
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

    /// Switches `poolType` safely: if the current contract / tokenIn / tokenOut fields belong to another
    /// pool type or are empty, automatically fills the canonical working preset so pricing never silently breaks.
    func switchingPoolType(to newType: PricePoolType, isBaseChain: Bool) -> OnChainPricePoolConfig {
        guard newType != poolType else { return self }
        if newType == .disabled {
            var copy = self
            copy.poolType = .disabled
            return copy
        }
        switch newType {
        case .slipstreamQuoter:
            let hasValidQuoterTokens = EVMAddressValidator.isValid(tokenInAddress)
                && EVMAddressValidator.isValid(tokenOutAddress)
            if hasValidQuoterTokens && poolOrStateViewAddress.caseInsensitiveCompare(Self.baseSlipstreamQuoterV2) == .orderedSame {
                var copy = self
                copy.poolType = .slipstreamQuoter
                return copy
            }
            return Self.baseAerodromeSlipstreamQuoterAeroUSDC(
                tickSpacing: quoterTickSpacing > 0 ? quoterTickSpacing : 100,
                quoteInputAmount: quoteInputAmount > 0 ? quoteInputAmount : 1.0,
                crossChain: !isBaseChain
            )
        case .aerodromeV2Quote:
            let hasValidTokens = EVMAddressValidator.isValid(tokenInAddress)
            if hasValidTokens && poolOrStateViewAddress.caseInsensitiveCompare(Self.baseAerodromeV2AeroUSDC) == .orderedSame {
                var copy = self
                copy.poolType = .aerodromeV2Quote
                return copy
            }
            return Self.baseAerodromeV2QuoteAeroUSDC(
                quoteInputAmount: quoteInputAmount > 0 ? quoteInputAmount : 1.0,
                crossChain: !isBaseChain
            )
        case .uniswapV4:
            if EVMAddressValidator.isValid(poolOrStateViewAddress) && v4PoolID.count == 66 {
                var copy = self
                copy.poolType = .uniswapV4
                return copy
            }
            return Self.ethereumUniswapV4xAeroUSDC()
        case .uniswapV3OrCL:
            return isBaseChain ? Self.baseAerodromeCLSpotAeroUSDC(crossChain: false) : Self.ethereumAeroCLxAeroUSDT()
        case .uniswapV2:
            return Self.baseAerodromeAeroUSDC()
        case .disabled:
            var copy = self
            copy.poolType = .disabled
            return copy
        }
    }

    func effectiveInputAmount(forActualBalance actualBalance: Double?) -> Double {
        let fallback = quoteInputAmount > 0 ? quoteInputAmount : 1.0
        switch quoteInputMode {
        case .fixedAmount:
            return fallback
        case .actualBalance:
            if let actualBalance, actualBalance > 0.000001 {
                return actualBalance
            }
            return fallback
        }
    }

    func displayLabelWithQuoteHint(actualBalance: Double? = nil, tokenSymbol: String = "AERO") -> String {
        let base = label.isEmpty ? poolType.displayName : label
        guard poolType.isQuoterMode else { return base }
        let amt = effectiveInputAmount(forActualBalance: actualBalance)
        let amtStr = NumberFormatterUtil.formatToken(amt, maxDecimals: 2)
        return "\(base) · 询价 \(amtStr) \(tokenSymbol)"
    }

    var shortIdentifier: String {
        switch poolType {
        case .uniswapV4:
            return NumberFormatterUtil.shortAddress(v4PoolID)
        case .uniswapV3OrCL, .uniswapV2, .slipstreamQuoter, .aerodromeV2Quote:
            return NumberFormatterUtil.shortAddress(poolOrStateViewAddress)
        case .disabled:
            return "未启用"
        }
    }

    var fullIdentifier: String {
        switch poolType {
        case .uniswapV4:
            return v4PoolID
        case .uniswapV3OrCL, .uniswapV2, .slipstreamQuoter, .aerodromeV2Quote:
            return poolOrStateViewAddress
        case .disabled:
            return ""
        }
    }
}

// MARK: - Rich Composable Status Bar Display Options

enum StatusBarIconMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case always = "always"
    case hidden = "hidden"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .always: return "显示装饰图标"
        case .hidden: return "隐藏图标（仅文字）"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "hidden"
        switch raw {
        case "always":
            self = .always
        default:
            // Legacy "warnings_only" migrates cleanly to .hidden: state is now shown via text color, not pop-up icons
            self = .hidden
        }
    }
}

enum StatusBarIconStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case templateDefault = "template"
    case catFill = "cat.fill"
    case catOutline = "cat"
    case sparkles = "sparkles"
    case circle = "circle.fill"
    case diamond = "diamond.fill"
    case bolt = "bolt.fill"
    case chart = "chart.line.uptrend.xyaxis"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .templateDefault: return "跟随模板默认"
        case .catFill: return "小猫（实心）"
        case .catOutline: return "小猫（线条）"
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
    case stackedValueDetail = "stacked_value_detail"
    case stackedLabelValue = "stacked_label_value"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .singleLine: return "单行"
        case .stackedEqual: return "双层等大（上下两行 · 极省宽）"
        case .stackedValueDetail: return "双层上大下小（主值在上 · 副值在下）"
        case .stackedLabelValue: return "双层上小下大（标签在上 · 主值在下）"
        }
    }

    var shortName: String {
        switch self {
        case .singleLine: return "单行"
        case .stackedEqual: return "双层等大"
        case .stackedValueDetail: return "上大下小"
        case .stackedLabelValue: return "上小下大"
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

enum StatusBarAlertKind: Equatable, Sendable {
    /// RPC 断开或区块严重滞后（>60s）— 状态栏小组件文字变红
    case critical
    /// 区块/节点延迟（20–60s）或部分链同步异常 — 状态栏小组件文字变黄
    case latency
    /// LP 仓位超出设定价格区间（受 showOutOfRangeWarning 开关控制）— 状态栏小组件文字变紫
    case outOfRange

    var colorLabel: String {
        switch self {
        case .critical: return "红"
        case .latency: return "黄"
        case .outOfRange: return "紫"
        }
    }

    var tooltipHint: String {
        switch self {
        case .critical: return "RPC 断开或区块滞后超过 60 秒"
        case .latency: return "节点响应较慢或区块延迟（20–60 秒）"
        case .outOfRange: return "LP 仓位超出价格区间（可在「外观与弹窗」关闭此提示）"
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

    /// 双行上行 / 下行自定义字号（0 表示跟随布局模式自动计算，有效范围 6.5...13.5 pt）
    var topFontSize: Double = 0
    var bottomFontSize: Double = 0
    /// 是否柔化较小那一行（副行）的透明度，使主数值更突出
    var dimSecondaryLine: Bool = true

    var iconMode: StatusBarIconMode = .always
    var iconStyle: StatusBarIconStyle = .templateDefault
    /// 是否在 LP 超出区间时将状态栏文字染为紫色提醒（关闭后超区间不变色，仅保留 RPC 延迟/断连染色）
    var showOutOfRangeWarning: Bool = true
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
    var showClaimGasInPopover: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layoutMode = try c.decodeIfPresent(StatusBarLayoutMode.self, forKey: .layoutMode) ?? .singleLine
        compactFont = try c.decodeIfPresent(Bool.self, forKey: .compactFont) ?? false
        stackedAlignment = try c.decodeIfPresent(StatusBarStackedAlignment.self, forKey: .stackedAlignment) ?? .center
        topFontSize = try c.decodeIfPresent(Double.self, forKey: .topFontSize) ?? 0
        bottomFontSize = try c.decodeIfPresent(Double.self, forKey: .bottomFontSize) ?? 0
        dimSecondaryLine = try c.decodeIfPresent(Bool.self, forKey: .dimSecondaryLine) ?? true
        iconMode = try c.decodeIfPresent(StatusBarIconMode.self, forKey: .iconMode) ?? .always
        iconStyle = try c.decodeIfPresent(StatusBarIconStyle.self, forKey: .iconStyle) ?? .templateDefault
        showOutOfRangeWarning = try c.decodeIfPresent(Bool.self, forKey: .showOutOfRangeWarning) ?? true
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
        showClaimGasInPopover = try c.decodeIfPresent(Bool.self, forKey: .showClaimGasInPopover) ?? true
    }

    func resolvedAlert(freshness: FreshnessLevel, outOfRange: Bool) -> StatusBarAlertKind? {
        switch freshness {
        case .critical:
            return .critical
        case .warning:
            return .latency
        case .fresh:
            if outOfRange && showOutOfRangeWarning {
                return .outOfRange
            }
            return nil
        }
    }

    func resolvedTopFontSize() -> Double {
        if topFontSize > 0 {
            return min(13.5, max(6.5, topFontSize))
        }
        switch layoutMode {
        case .singleLine: return compactFont ? 11.5 : 13.0
        case .stackedEqual: return compactFont ? 8.5 : 9.2
        case .stackedValueDetail: return compactFont ? 10.5 : 11.2
        case .stackedLabelValue: return compactFont ? 7.2 : 7.8
        }
    }

    func resolvedBottomFontSize() -> Double {
        if bottomFontSize > 0 {
            return min(13.0, max(6.5, bottomFontSize))
        }
        switch layoutMode {
        case .singleLine: return compactFont ? 11.5 : 13.0
        case .stackedEqual: return compactFont ? 8.5 : 9.2
        case .stackedValueDetail: return compactFont ? 7.5 : 8.0
        case .stackedLabelValue: return compactFont ? 10.2 : 11.2
        }
    }

    static func presetStandard() -> StatusBarDisplayOptions {
        StatusBarDisplayOptions()
    }

    static func presetStackedHeroTop() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .stackedValueDetail
        o.compactFont = false
        o.stackedAlignment = .trailing
        o.topFontSize = 11.2
        o.bottomFontSize = 8.0
        o.dimSecondaryLine = true
        o.iconMode = .hidden
        o.showTokenAmount = true
        o.showTokenSymbol = false
        o.showUSDValue = true
        o.showDollarSign = true
        o.tokenDecimals = 2
        o.usdDecimals = 2
        o.valueOrder = .tokenFirst
        return o
    }

    static func presetStackedCompact() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .stackedEqual
        o.compactFont = true
        o.stackedAlignment = .trailing
        o.iconMode = .hidden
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
        o.iconMode = .hidden
        o.showTokenSymbol = true
        o.showUSDValue = false
        o.tokenDecimals = 2
        return o
    }

    static func presetCompactDual() -> StatusBarDisplayOptions {
        var o = StatusBarDisplayOptions()
        o.layoutMode = .singleLine
        o.compactFont = true
        o.iconMode = .hidden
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

        case .stackedEqual, .stackedValueDetail:
            if let t = tokenWithSym, let u = rawUSD {
                let topBase = (valueOrder == .tokenFirst) ? t : u
                let botBase = (valueOrder == .tokenFirst) ? u : t
                let top = joinWithPrefix(topBase)
                let bot = extraText.map { "\(botBase) \($0)" } ?? botBase
                return StatusBarRenderedContent(layoutMode: layoutMode, topLine: top, bottomLine: bot)
            }
            if let t = tokenWithSym, let num = rawTokenNum {
                if let ext = extraText {
                    return StatusBarRenderedContent(layoutMode: layoutMode, topLine: joinWithPrefix(t), bottomLine: ext)
                }
                if !pfx.isEmpty {
                    return StatusBarRenderedContent(layoutMode: layoutMode, topLine: t, bottomLine: pfx)
                }
                if showTokenSymbol && !sym.isEmpty {
                    return StatusBarRenderedContent(
                        layoutMode: layoutMode,
                        topLine: layoutMode == .stackedValueDetail ? num : sym,
                        bottomLine: layoutMode == .stackedValueDetail ? sym : num
                    )
                }
                return StatusBarRenderedContent(layoutMode: layoutMode, topLine: num, bottomLine: nil)
            }
            if let u = rawUSD {
                if let ext = extraText {
                    return StatusBarRenderedContent(layoutMode: layoutMode, topLine: joinWithPrefix(u), bottomLine: ext)
                }
                if !pfx.isEmpty {
                    return StatusBarRenderedContent(layoutMode: layoutMode, topLine: u, bottomLine: pfx)
                }
                if showTokenSymbol && !sym.isEmpty {
                    return StatusBarRenderedContent(
                        layoutMode: layoutMode,
                        topLine: layoutMode == .stackedValueDetail ? u : sym,
                        bottomLine: layoutMode == .stackedValueDetail ? sym : u
                    )
                }
                return StatusBarRenderedContent(layoutMode: layoutMode, topLine: u, bottomLine: nil)
            }
            return StatusBarRenderedContent(
                layoutMode: layoutMode,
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

struct PinnedAeroPosition: Codable, Identifiable, Equatable, Sendable {
    var tokenID: String
    var poolAddress: String
    var gaugeAddress: String
    var token0Symbol: String
    var token1Symbol: String
    var decimals0: Int
    var decimals1: Int
    var tickSpacing: Int
    /// true = Ethereum / Base Aero `earned(address, uint256[])`; false = Legacy Aerodrome `earned(address, uint256)`
    var usesArrayEarned: Bool

    var id: String { "\(gaugeAddress.lowercased())-\(tokenID)" }

    init(
        tokenID: String,
        poolAddress: String,
        gaugeAddress: String,
        token0Symbol: String,
        token1Symbol: String,
        decimals0: Int = 18,
        decimals1: Int = 18,
        tickSpacing: Int = 0,
        usesArrayEarned: Bool = true
    ) {
        self.tokenID = tokenID
        self.poolAddress = poolAddress
        self.gaugeAddress = gaugeAddress
        self.token0Symbol = token0Symbol
        self.token1Symbol = token1Symbol
        self.decimals0 = decimals0
        self.decimals1 = decimals1
        self.tickSpacing = tickSpacing
        self.usesArrayEarned = usesArrayEarned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tokenID = try c.decode(String.self, forKey: .tokenID)
        poolAddress = try c.decode(String.self, forKey: .poolAddress)
        gaugeAddress = try c.decode(String.self, forKey: .gaugeAddress)
        token0Symbol = try c.decodeIfPresent(String.self, forKey: .token0Symbol) ?? "T0"
        token1Symbol = try c.decodeIfPresent(String.self, forKey: .token1Symbol) ?? "T1"
        decimals0 = try c.decodeIfPresent(Int.self, forKey: .decimals0) ?? 18
        decimals1 = try c.decodeIfPresent(Int.self, forKey: .decimals1) ?? 18
        tickSpacing = try c.decodeIfPresent(Int.self, forKey: .tickSpacing) ?? 0
        usesArrayEarned = try c.decodeIfPresent(Bool.self, forKey: .usesArrayEarned) ?? true
    }
}

struct AeroChainSource: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var enabled: Bool
    var label: String
    var networkPreset: AeroNetworkPreset
    var rpcPool: RPCPoolConfig
    var multicall3Address: String
    /// 留空则自动复用主监控项的 wallet accountAddress
    var accountAddress: String
    var clFactoryAddress: String
    var positionManagerAddress: String
    var specificGaugeAddress: String
    /// 旧版兼容字段：已勾选的 NFT tokenIDs
    var selectedTokenIDs: [String]
    /// 配置期扫描并勾选锁定的精确仓位绑定（运行期直连，绝不重复扫描 CLFactory 全厂！）
    var pinnedPositions: [PinnedAeroPosition]
    /// true 表示已进入配置期扫描模式（空 pinnedPositions 时运行期不扫厂，而是提示前往配置扫描）；false 仅用于旧版 config.json 升级后自动首次固化一次
    var hasCompletedPositionScan: Bool

    init(
        id: UUID = UUID(),
        enabled: Bool = true,
        label: String,
        networkPreset: AeroNetworkPreset,
        rpcPool: RPCPoolConfig,
        multicall3Address: String = MonitorItemConfig.canonicalMulticall3,
        accountAddress: String = "",
        clFactoryAddress: String,
        positionManagerAddress: String,
        specificGaugeAddress: String = "",
        selectedTokenIDs: [String] = [],
        pinnedPositions: [PinnedAeroPosition] = [],
        hasCompletedPositionScan: Bool = true
    ) {
        self.id = id
        self.enabled = enabled
        self.label = label
        self.networkPreset = networkPreset
        self.rpcPool = rpcPool
        self.multicall3Address = multicall3Address
        self.accountAddress = accountAddress
        self.clFactoryAddress = clFactoryAddress
        self.positionManagerAddress = positionManagerAddress
        self.specificGaugeAddress = specificGaugeAddress
        self.selectedTokenIDs = selectedTokenIDs
        self.pinnedPositions = pinnedPositions
        self.hasCompletedPositionScan = hasCompletedPositionScan
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        networkPreset = try c.decodeIfPresent(AeroNetworkPreset.self, forKey: .networkPreset) ?? .baseMainnet
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? networkPreset.shortBadge
        rpcPool = try c.decodeIfPresent(RPCPoolConfig.self, forKey: .rpcPool) ?? networkPreset.defaultRPCPool
        multicall3Address = try c.decodeIfPresent(String.self, forKey: .multicall3Address) ?? MonitorItemConfig.canonicalMulticall3
        accountAddress = try c.decodeIfPresent(String.self, forKey: .accountAddress) ?? ""
        var decodedFactory = try c.decodeIfPresent(String.self, forKey: .clFactoryAddress) ?? networkPreset.defaultCLFactory
        var decodedPM = try c.decodeIfPresent(String.self, forKey: .positionManagerAddress) ?? networkPreset.defaultPositionManager
        // Seamless v0.1.5 -> v0.1.6 migration: upgrade Base preset from legacy Aerodrome v1 to unified Base Aero
        if networkPreset == .baseMainnet,
           decodedFactory.caseInsensitiveCompare(AeroNetworkPreset.baseLegacyCLFactory) == .orderedSame,
           decodedPM.caseInsensitiveCompare(AeroNetworkPreset.baseLegacyPositionManager) == .orderedSame {
            decodedFactory = AeroNetworkPreset.baseAeroCLFactory
            decodedPM = AeroNetworkPreset.baseAeroPositionManager
        }
        clFactoryAddress = decodedFactory
        positionManagerAddress = decodedPM
        specificGaugeAddress = try c.decodeIfPresent(String.self, forKey: .specificGaugeAddress) ?? ""
        selectedTokenIDs = try c.decodeIfPresent([String].self, forKey: .selectedTokenIDs) ?? []
        let decodedPinned = try c.decodeIfPresent([PinnedAeroPosition].self, forKey: .pinnedPositions) ?? []
        pinnedPositions = decodedPinned
        hasCompletedPositionScan = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedPositionScan) ?? !decodedPinned.isEmpty
    }

    static func presetBaseAerodrome(accountAddress: String = "") -> AeroChainSource {
        AeroChainSource(
            label: "Base",
            networkPreset: .baseMainnet,
            rpcPool: .defaultBase(),
            multicall3Address: MonitorItemConfig.canonicalMulticall3,
            accountAddress: accountAddress,
            clFactoryAddress: AeroNetworkPreset.baseMainnet.defaultCLFactory,
            positionManagerAddress: AeroNetworkPreset.baseMainnet.defaultPositionManager,
            pinnedPositions: [],
            hasCompletedPositionScan: true
        )
    }

    static func presetBaseAerodromeLegacy(accountAddress: String = "") -> AeroChainSource {
        AeroChainSource(
            label: "Base v1",
            networkPreset: .baseAerodromeLegacy,
            rpcPool: .defaultBase(),
            multicall3Address: MonitorItemConfig.canonicalMulticall3,
            accountAddress: accountAddress,
            clFactoryAddress: AeroNetworkPreset.baseAerodromeLegacy.defaultCLFactory,
            positionManagerAddress: AeroNetworkPreset.baseAerodromeLegacy.defaultPositionManager,
            pinnedPositions: [],
            hasCompletedPositionScan: true
        )
    }

    static func presetEthereumAero(accountAddress: String = "") -> AeroChainSource {
        AeroChainSource(
            label: "ETH",
            networkPreset: .ethereumMainnet,
            rpcPool: .defaultEthereum(),
            multicall3Address: MonitorItemConfig.canonicalMulticall3,
            accountAddress: accountAddress,
            clFactoryAddress: AeroNetworkPreset.ethereumMainnet.defaultCLFactory,
            positionManagerAddress: AeroNetworkPreset.ethereumMainnet.defaultPositionManager,
            pinnedPositions: [],
            hasCompletedPositionScan: true
        )
    }

    var displayBadge: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? networkPreset.shortBadge : trimmed
    }
}

struct AeroTemplateOptions: Codable, Equatable, Sendable {
    var networkPreset: AeroNetworkPreset = .ethereumMainnet
    var clFactoryAddress: String = AeroNetworkPreset.ethereumMainnet.defaultCLFactory
    var positionManagerAddress: String = AeroNetworkPreset.ethereumMainnet.defaultPositionManager
    var rewardSymbol: String = "AERO"
    var specificGaugeAddress: String = ""
    var pricePool: OnChainPricePoolConfig = .ethereumUniswapV4xAeroUSDC()
    /// 旧版兼容字段：主链已勾选的 NFT tokenIDs
    var primarySelectedTokenIDs: [String] = []
    /// 主链已扫描锁定的精确仓位绑定（运行期直连，零全厂扫描）
    var primaryPinnedPositions: [PinnedAeroPosition] = []
    /// true = 已完成配置扫描（新建默认 true）；旧版 config.json 解码默认为 false 触发一次性自动固化
    var primaryHasCompletedPositionScan: Bool = true
    /// 额外聚合的跨链或多钱包 Aero / Aerodrome 仓位来源
    var extraSources: [AeroChainSource] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        networkPreset = try c.decodeIfPresent(AeroNetworkPreset.self, forKey: .networkPreset) ?? .ethereumMainnet
        var decodedFactory = try c.decodeIfPresent(String.self, forKey: .clFactoryAddress) ?? networkPreset.defaultCLFactory
        var decodedPM = try c.decodeIfPresent(String.self, forKey: .positionManagerAddress) ?? networkPreset.defaultPositionManager
        if networkPreset == .baseMainnet,
           decodedFactory.caseInsensitiveCompare(AeroNetworkPreset.baseLegacyCLFactory) == .orderedSame,
           decodedPM.caseInsensitiveCompare(AeroNetworkPreset.baseLegacyPositionManager) == .orderedSame {
            decodedFactory = AeroNetworkPreset.baseAeroCLFactory
            decodedPM = AeroNetworkPreset.baseAeroPositionManager
        }
        clFactoryAddress = decodedFactory
        positionManagerAddress = decodedPM
        rewardSymbol = try c.decodeIfPresent(String.self, forKey: .rewardSymbol) ?? "AERO"
        specificGaugeAddress = try c.decodeIfPresent(String.self, forKey: .specificGaugeAddress) ?? ""
        pricePool = try c.decodeIfPresent(OnChainPricePoolConfig.self, forKey: .pricePool) ?? networkPreset.defaultPricePool
        primarySelectedTokenIDs = try c.decodeIfPresent([String].self, forKey: .primarySelectedTokenIDs) ?? []
        let decodedPinned = try c.decodeIfPresent([PinnedAeroPosition].self, forKey: .primaryPinnedPositions) ?? []
        primaryPinnedPositions = decodedPinned
        primaryHasCompletedPositionScan = try c.decodeIfPresent(Bool.self, forKey: .primaryHasCompletedPositionScan) ?? !decodedPinned.isEmpty
        extraSources = try c.decodeIfPresent([AeroChainSource].self, forKey: .extraSources) ?? []
    }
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
    /// Claim Rewards 三档 Gas 费用独立刷新间隔（秒），0 表示仅手动刷新；默认 120 秒
    var gasRefreshIntervalSeconds: Int
    var statusBarDisplay: StatusBarDisplayOptions

    var aeroOptions: AeroTemplateOptions
    var tokenBalanceOptions: TokenBalanceOptions
    var customCallOptions: CustomCallOptions

    static let canonicalMulticall3 = "0xcA11bde05977b3631167028862bE2a173976CA11"

    enum CodingKeys: String, CodingKey {
        case id, name, kind, rpcPool, multicall3Address, accountAddress
        case refreshIntervalSeconds, gasRefreshIntervalSeconds, statusBarDisplay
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
        gasRefreshIntervalSeconds: Int = 120,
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
        self.gasRefreshIntervalSeconds = gasRefreshIntervalSeconds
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
        gasRefreshIntervalSeconds = (try? c.decode(Int.self, forKey: .gasRefreshIntervalSeconds)) ?? 120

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
        try c.encode(gasRefreshIntervalSeconds, forKey: .gasRefreshIntervalSeconds)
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

    /// 汇总该 Aero 监控项下的所有已启用链/钱包来源（第 0 项始终为主来源，id 固定为 monitor.id）
    func resolvedAeroSources() -> [AeroChainSource] {
        var sources: [AeroChainSource] = [
            AeroChainSource(
                id: id,
                enabled: true,
                label: aeroOptions.networkPreset.shortBadge,
                networkPreset: aeroOptions.networkPreset,
                rpcPool: rpcPool,
                multicall3Address: multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? MonitorItemConfig.canonicalMulticall3
                    : multicall3Address,
                accountAddress: accountAddress,
                clFactoryAddress: aeroOptions.clFactoryAddress,
                positionManagerAddress: aeroOptions.positionManagerAddress,
                specificGaugeAddress: aeroOptions.specificGaugeAddress,
                selectedTokenIDs: aeroOptions.primarySelectedTokenIDs,
                pinnedPositions: aeroOptions.primaryPinnedPositions,
                hasCompletedPositionScan: aeroOptions.primaryHasCompletedPositionScan
            )
        ]

        for extra in aeroOptions.extraSources where extra.enabled {
            var resolved = extra
            if resolved.accountAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved.accountAddress = accountAddress
            }
            if resolved.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved.multicall3Address = MonitorItemConfig.canonicalMulticall3
            }
            if resolved.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved.label = resolved.networkPreset.shortBadge
            }
            sources.append(resolved)
        }
        return sources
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
