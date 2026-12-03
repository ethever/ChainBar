import CChainBarCore
import Foundation

enum FetchMode: String, Sendable {
    /// Minimal RPC payload used while sitting in the menu bar (Popover & Main Window closed)
    case lightweight = "lightweight"
    /// Complete detail refresh used on startup, when opening UI, or periodically in background
    case full = "full"
}

enum RPCPoolError: LocalizedError, Sendable {
    case noEnabledEndpoints
    case staleBlock(highestReturned: UInt64, localBlock: UInt64)
    case allEndpointsFailed(String)
    case coreError(String)

    var errorDescription: String? {
        switch self {
        case .noEnabledEndpoints:
            return "未配置任何已启用的 RPC 节点，请在「配置」中添加至少一个节点。"
        case .staleBlock(let got, let local):
            if got == 0 && local == 0 {
                return "节点返回区块 #0（尚未同步完成），已跳过。"
            }
            if got == local {
                return "各节点当前仍停留在区块 #\(local)（暂无更高区块），保持本地数据。"
            }
            return "节点返回区块 #\(got) 低于本地 #\(local)，已跳过旧区块。"
        case .allEndpointsFailed(let lastErr):
            return lastErr.contains("所有已启用") ? lastErr : "所有已启用 RPC 节点请求均失败（最后错误：\(lastErr)）"
        case .coreError(let msg):
            return msg
        }
    }
}

struct RPCEndpointProbeResult: Equatable, Sendable {
    let endpointID: UUID
    let success: Bool
    let message: String
    let blockNumber: UInt64?
    let latencyMs: Int?
}

struct BasePriceProbeEntry: Equatable, Sendable {
    let label: String
    let priceUSD: Double
}

struct BasePriceProbeResult: Equatable, Sendable {
    let chainID: UInt64
    let blockNumber: UInt64
    let winnerLabel: String
    let latencyMs: Int
    let entries: [BasePriceProbeEntry]
}

// MARK: - Swift <-> Rust (Alloy) C FFI Bridge

enum RustCoreBridge {

    // MARK: - Internal JSON Wire DTOs

    private struct FfiEnvelope<T: Decodable>: Decodable {
        let ok: Bool
        let data: T?
        let errorKind: String?
        let error: String?
        let staleHighestReturned: UInt64?
        let staleLocalBlock: UInt64?
    }

    private struct PriorHeadDto: Encodable {
        let sourceID: String
        let chainID: UInt64
        let blockNumber: UInt64
    }

    private struct FetchSnapshotRequestDto: Encodable {
        let monitorID: String
        let kind: String
        let mode: String
        let rpcPool: RPCPoolConfig
        let multicall3Address: String
        let accountAddress: String
        let rewardSymbol: String
        let aeroSources: [AeroChainSource]
        let aeroPricePool: OnChainPricePoolConfig?
        let tokenBalanceOptions: TokenBalanceOptions?
        let customCallOptions: CustomCallOptions?
        let priorBlockNumber: UInt64
        let priorChainID: UInt64?
        let priorChainHeads: [PriorHeadDto]
    }

    private struct DiscoverPositionsRequestDto: Encodable {
        let source: AeroChainSource
    }

    private struct ProbeEndpointRequestDto: Encodable {
        let endpoint: RPCEndpoint
        let multicall3Address: String
        let timeoutSeconds: Int
    }

    private struct ProbePoolRequestDto: Encodable {
        let pool: RPCPoolConfig
        let multicall3Address: String
    }

    private struct EstimateClaimGasRequestDto: Encodable {
        let kind: String
        let accountAddress: String
        let rpcPool: RPCPoolConfig
        let multicall3Address: String
        let aeroSources: [AeroChainSource]
    }

    private struct GasTierQuoteDto: Decodable {
        let label: String
        let totalFeeGwei: Double
        let priorityFeeGwei: Double
        let ethCost: Double
        let usdCost: Double?
    }

    private struct ChainClaimGasDto: Decodable {
        let sourceID: String
        let chainID: UInt64
        let chainLabel: String
        let nativeSymbol: String
        let updatedAtUnix: Double
        let blockNumber: UInt64
        let usedRPCLabel: String
        let gasUnits: UInt64
        let txCount: Int
        let isEstimatedFallback: Bool
        let baseFeeGwei: Double
        let l1DataFeeEth: Double
        let nativePriceUSD: Double?
        let slow: GasTierQuoteDto
        let standard: GasTierQuoteDto
        let fast: GasTierQuoteDto
        let error: String?
    }

    private struct ClaimGasReportDto: Decodable {
        let updatedAtUnix: Double
        let chains: [ChainClaimGasDto]
    }

    private struct ChainSourceHeadDto: Decodable {
        let sourceID: String
        let label: String
        let chainID: UInt64
        let blockNumber: UInt64
        let blockTimestamp: Double
        let usedMulticall3: Bool
        let usedRPCURL: String
        let usedRPCLabel: String
        let latencyMs: Int
    }

    private struct AeroPositionDetailDto: Decodable {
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
    }

    private struct KeyMetricDto: Decodable {
        let label: String
        let value: String
        let secondary: String?
    }

    private struct SnapshotResponseDto: Decodable {
        let monitorID: String
        let fetchedAtUnix: Double
        let blockNumber: UInt64
        let blockTimestamp: Double
        let chainID: UInt64
        let usedMulticall3: Bool
        let usedRPCURL: String
        let usedRPCLabel: String
        let latencyMs: Int
        let rawPrimaryAmount: Double?
        let rawPrimarySymbol: String?
        let rawUSDValue: Double?
        let rawDailyAmount: Double?
        let statusBarBadgeWarning: Bool
        let hasPartialSyncWarning: Bool
        let heroTitle: String
        let heroPrimaryValue: String
        let heroSecondaryValue: String?
        let dailyRateText: String?
        let estimatedAPRPercent: Double?
        let priceSourceSummary: String?
        let metrics: [KeyMetricDto]
        let aeroPositions: [AeroPositionDetailDto]
        let chainHeads: [ChainSourceHeadDto]
        let autoPinnedBySourceID: [String: [PinnedAeroPosition]]
        let note: String?

        func toMonitorSnapshot(display: StatusBarDisplayOptions, fallbackMonitorID: UUID) -> MonitorSnapshot {
            let statusText = display.format(
                amount: rawPrimaryAmount,
                symbol: rawPrimarySymbol,
                usd: rawUSDValue,
                dailyAmount: rawDailyAmount,
                aprPercent: estimatedAPRPercent
            )
            var autoPinned: [UUID: [PinnedAeroPosition]] = [:]
            for (k, v) in autoPinnedBySourceID {
                if let uuid = UUID(uuidString: k) {
                    autoPinned[uuid] = v
                }
            }
            return MonitorSnapshot(
                monitorID: UUID(uuidString: monitorID) ?? fallbackMonitorID,
                fetchedAt: Date(timeIntervalSince1970: fetchedAtUnix),
                blockNumber: blockNumber,
                blockTimestamp: blockTimestamp,
                chainID: chainID,
                usedMulticall3: usedMulticall3,
                usedRPCURL: usedRPCURL,
                usedRPCLabel: usedRPCLabel,
                latencyMs: latencyMs,
                rawPrimaryAmount: rawPrimaryAmount,
                rawPrimarySymbol: rawPrimarySymbol,
                rawUSDValue: rawUSDValue,
                rawDailyAmount: rawDailyAmount,
                statusBarText: statusText,
                statusBarBadgeWarning: statusBarBadgeWarning,
                hasPartialSyncWarning: hasPartialSyncWarning,
                heroTitle: heroTitle,
                heroPrimaryValue: heroPrimaryValue,
                heroSecondaryValue: heroSecondaryValue,
                dailyRateText: dailyRateText,
                estimatedAPRPercent: estimatedAPRPercent,
                priceSourceSummary: priceSourceSummary,
                metrics: metrics.map { KeyMetric(label: $0.label, value: $0.value, secondary: $0.secondary) },
                aeroPositions: aeroPositions.map {
                    AeroPositionDetail(
                        chainID: $0.chainID,
                        chainLabel: $0.chainLabel,
                        tokenID: $0.tokenID,
                        poolAddress: $0.poolAddress,
                        gaugeAddress: $0.gaugeAddress,
                        token0Symbol: $0.token0Symbol,
                        token1Symbol: $0.token1Symbol,
                        tickSpacing: $0.tickSpacing,
                        tickLower: $0.tickLower,
                        tickUpper: $0.tickUpper,
                        currentTick: $0.currentTick,
                        inRange: $0.inRange,
                        amount0: $0.amount0,
                        amount1: $0.amount1,
                        liquidityUSD: $0.liquidityUSD,
                        priceUnitLabel: $0.priceUnitLabel,
                        currentPrice: $0.currentPrice,
                        rangeMinPrice: $0.rangeMinPrice,
                        rangeMaxPrice: $0.rangeMaxPrice,
                        earnedReward: $0.earnedReward,
                        deferredReward: $0.deferredReward
                    )
                },
                chainHeads: chainHeads.map {
                    ChainSourceHead(
                        sourceID: UUID(uuidString: $0.sourceID) ?? fallbackMonitorID,
                        label: $0.label,
                        chainID: $0.chainID,
                        blockNumber: $0.blockNumber,
                        blockTimestamp: $0.blockTimestamp,
                        usedMulticall3: $0.usedMulticall3,
                        usedRPCURL: $0.usedRPCURL,
                        usedRPCLabel: $0.usedRPCLabel,
                        latencyMs: $0.latencyMs
                    )
                },
                autoPinnedBySourceID: autoPinned,
                note: note
            )
        }
    }

    private struct DiscoveredStakedPositionDto: Decodable {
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
    }

    private struct DiscoverPositionsResponseDto: Decodable {
        let positions: [DiscoveredStakedPositionDto]
        let scannedGaugeCount: Int
    }

    private struct EndpointProbeResultDto: Decodable {
        let endpointID: String
        let success: Bool
        let message: String
        let blockNumber: UInt64?
        let latencyMs: Int?
    }

    private struct BasePriceProbeEntryDto: Decodable {
        let label: String
        let priceUSD: Double
    }

    private struct BasePriceProbeResponseDto: Decodable {
        let chainID: UInt64
        let blockNumber: UInt64
        let winnerLabel: String
        let latencyMs: Int
        let entries: [BasePriceProbeEntryDto]
    }

    // MARK: - Low-level FFI Invoke Helpers

    private static func decodeEnvelope<T: Decodable>(from ptr: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let ptr else {
            throw RPCPoolError.coreError("Rust 核心返回空指针")
        }
        defer { chainbar_free_string(ptr) }
        let jsonString = String(cString: ptr)
        guard let data = jsonString.data(using: .utf8) else {
            throw RPCPoolError.coreError("Rust 核心返回非 UTF-8 响应")
        }
        let env = try JSONDecoder().decode(FfiEnvelope<T>.self, from: data)
        if env.ok, let payload = env.data {
            return payload
        }
        switch env.errorKind {
        case "stale_block":
            throw RPCPoolError.staleBlock(
                highestReturned: env.staleHighestReturned ?? 0,
                localBlock: env.staleLocalBlock ?? 0
            )
        case "no_enabled_endpoints":
            throw RPCPoolError.noEnabledEndpoints
        case "all_endpoints_failed":
            throw RPCPoolError.allEndpointsFailed(env.error ?? "未知 RPC 错误")
        default:
            throw RPCPoolError.coreError(env.error ?? "未知 Rust 核心错误")
        }
    }

    private static func invokeJSON<Req: Encodable, Resp: Decodable>(
        _ request: Req,
        call: @Sendable (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    ) throws -> Resp {
        let encoded = try JSONEncoder().encode(request)
        guard let jsonStr = String(data: encoded, encoding: .utf8) else {
            throw RPCPoolError.coreError("无法序列化 FFI 请求 JSON")
        }
        let ptr = jsonStr.withCString { cStr in
            call(cStr)
        }
        return try decodeEnvelope(from: ptr)
    }

    // MARK: - Public Synchronous Utilities

    static func coreVersion() -> String {
        (try? decodeEnvelope(from: chainbar_core_version())) ?? "chainbar-core (Rust + Alloy)"
    }

    static func runCoreSelfTest() throws -> String {
        try decodeEnvelope(from: chainbar_core_self_test())
    }

    // MARK: - Public Async Blockchain Engine Operations

    static func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?
    ) async throws -> MonitorSnapshot {
        let priorHeads: [PriorHeadDto] = (lastSnapshot?.chainHeads ?? []).map {
            PriorHeadDto(sourceID: $0.sourceID.uuidString, chainID: $0.chainID, blockNumber: $0.blockNumber)
        }
        let sameMonitor = (lastSnapshot?.monitorID == config.id)
        let req = FetchSnapshotRequestDto(
            monitorID: config.id.uuidString,
            kind: config.kind.rawValue,
            mode: mode.rawValue,
            rpcPool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            accountAddress: config.accountAddress,
            rewardSymbol: config.aeroOptions.rewardSymbol,
            aeroSources: config.kind == .aeroRewards ? config.resolvedAeroSources() : [],
            aeroPricePool: config.kind == .aeroRewards ? config.aeroOptions.pricePool : nil,
            tokenBalanceOptions: config.kind == .tokenBalance ? config.tokenBalanceOptions : nil,
            customCallOptions: config.kind == .customEthCall ? config.customCallOptions : nil,
            priorBlockNumber: sameMonitor ? (lastSnapshot?.blockNumber ?? 0) : 0,
            priorChainID: sameMonitor ? lastSnapshot?.chainID : nil,
            priorChainHeads: sameMonitor ? priorHeads : []
        )

        let display = config.statusBarDisplay
        let monitorID = config.id
        return try await Task.detached(priority: .userInitiated) {
            let dto: SnapshotResponseDto = try invokeJSON(req) { chainbar_fetch_snapshot($0) }
            return dto.toMonitorSnapshot(display: display, fallbackMonitorID: monitorID)
        }.value
    }

    static func discoverStakedPositions(
        for source: AeroChainSource
    ) async throws -> (positions: [DiscoveredStakedPosition], scannedGaugeCount: Int) {
        let req = DiscoverPositionsRequestDto(source: source)
        return try await Task.detached(priority: .userInitiated) {
            let dto: DiscoverPositionsResponseDto = try invokeJSON(req) {
                chainbar_discover_staked_positions($0)
            }
            let positions = dto.positions.map {
                DiscoveredStakedPosition(
                    tokenID: $0.tokenID,
                    chainLabel: $0.chainLabel,
                    poolAddress: $0.poolAddress,
                    gaugeAddress: $0.gaugeAddress,
                    token0Symbol: $0.token0Symbol,
                    token1Symbol: $0.token1Symbol,
                    decimals0: $0.decimals0,
                    decimals1: $0.decimals1,
                    tickSpacing: $0.tickSpacing,
                    inRange: $0.inRange,
                    liquidityUSD: $0.liquidityUSD,
                    earnedReward: $0.earnedReward,
                    usesArrayEarned: $0.usesArrayEarned
                )
            }
            return (positions, dto.scannedGaugeCount)
        }.value
    }

    static func probeEndpoint(
        _ endpoint: RPCEndpoint,
        multicall3Address: String,
        timeoutSeconds: Int = 6
    ) async -> RPCEndpointProbeResult {
        let req = ProbeEndpointRequestDto(
            endpoint: endpoint,
            multicall3Address: multicall3Address,
            timeoutSeconds: timeoutSeconds
        )
        return await Task.detached(priority: .userInitiated) {
            do {
                let dto: EndpointProbeResultDto = try invokeJSON(req) { chainbar_probe_endpoint($0) }
                return RPCEndpointProbeResult(
                    endpointID: UUID(uuidString: dto.endpointID) ?? endpoint.id,
                    success: dto.success,
                    message: dto.message,
                    blockNumber: dto.blockNumber,
                    latencyMs: dto.latencyMs
                )
            } catch {
                return RPCEndpointProbeResult(
                    endpointID: endpoint.id,
                    success: false,
                    message: error.localizedDescription,
                    blockNumber: nil,
                    latencyMs: nil
                )
            }
        }.value
    }

    static func probeAllEnabled(
        pool: RPCPoolConfig,
        multicall3Address: String
    ) async -> [UUID: RPCEndpointProbeResult] {
        let req = ProbePoolRequestDto(pool: pool, multicall3Address: multicall3Address)
        return await Task.detached(priority: .userInitiated) {
            do {
                let dtos: [EndpointProbeResultDto] = try invokeJSON(req) { chainbar_probe_pool($0) }
                var map: [UUID: RPCEndpointProbeResult] = [:]
                for dto in dtos {
                    if let uuid = UUID(uuidString: dto.endpointID) {
                        map[uuid] = RPCEndpointProbeResult(
                            endpointID: uuid,
                            success: dto.success,
                            message: dto.message,
                            blockNumber: dto.blockNumber,
                            latencyMs: dto.latencyMs
                        )
                    }
                }
                return map
            } catch {
                return [:]
            }
        }.value
    }

    static func probeBasePricesLive() async throws -> BasePriceProbeResult {
        try await Task.detached(priority: .userInitiated) {
            let dto: BasePriceProbeResponseDto = try decodeEnvelope(from: chainbar_probe_base_prices())
            return BasePriceProbeResult(
                chainID: dto.chainID,
                blockNumber: dto.blockNumber,
                winnerLabel: dto.winnerLabel,
                latencyMs: dto.latencyMs,
                entries: dto.entries.map { BasePriceProbeEntry(label: $0.label, priceUSD: $0.priceUSD) }
            )
        }.value
    }

    static func estimateClaimGas(config: MonitorItemConfig) async throws -> ClaimGasReport {
        let req = EstimateClaimGasRequestDto(
            kind: config.kind.rawValue,
            accountAddress: config.accountAddress,
            rpcPool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            aeroSources: config.kind == .aeroRewards ? config.resolvedAeroSources() : []
        )
        return try await Task.detached(priority: .utility) {
            let dto: ClaimGasReportDto = try invokeJSON(req) { chainbar_estimate_claim_gas($0) }
            func mapTier(_ t: GasTierQuoteDto) -> GasTierQuote {
                GasTierQuote(
                    label: t.label,
                    totalFeeGwei: t.totalFeeGwei,
                    priorityFeeGwei: t.priorityFeeGwei,
                    ethCost: t.ethCost,
                    usdCost: t.usdCost
                )
            }
            return ClaimGasReport(
                updatedAt: Date(timeIntervalSince1970: dto.updatedAtUnix),
                chains: dto.chains.map { c in
                    ChainClaimGas(
                        sourceID: c.sourceID,
                        chainID: c.chainID,
                        chainLabel: c.chainLabel,
                        nativeSymbol: c.nativeSymbol,
                        updatedAt: Date(timeIntervalSince1970: c.updatedAtUnix),
                        blockNumber: c.blockNumber,
                        usedRPCLabel: c.usedRPCLabel,
                        gasUnits: c.gasUnits,
                        txCount: c.txCount,
                        isEstimatedFallback: c.isEstimatedFallback,
                        baseFeeGwei: c.baseFeeGwei,
                        l1DataFeeEth: c.l1DataFeeEth,
                        nativePriceUSD: c.nativePriceUSD,
                        slow: mapTier(c.slow),
                        standard: mapTier(c.standard),
                        fast: mapTier(c.fast),
                        error: c.error
                    )
                }
            )
        }.value
    }
}
