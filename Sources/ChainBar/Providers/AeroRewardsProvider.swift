import Foundation

actor AeroRewardsProvider: MonitorProvider {
    private struct PoolGaugePair: Sendable {
        let poolAddress: String
        let gaugeAddress: String
    }

    private struct DiscoveredGauge: Sendable {
        let poolAddress: String
        let gaugeAddress: String
        let token0: String
        let token1: String
        let symbol0: String
        let symbol1: String
        let decimals0: Int
        let decimals1: Int
        let tickSpacing: Int
    }

    private struct PairCacheEntry: Sendable {
        let fetchedAt: Date
        let pairs: [PoolGaugePair]
    }

    private struct SourceFetchResult: Sendable {
        let sourceKey: String
        let source: AeroChainSource
        let chainHead: ChainSourceHead
        let usedRPCURL: String
        let earned: Double
        let deferred: Double
        let liquidityUSD: Double
        let hasLiquidityUSD: Bool
        let anyOutOfRange: Bool
        let positions: [AeroPositionDetail]
        let dailyAeroRate: Double?
        let inlinePriceUSD: Double?
        let latencyMs: Int
        /// Populated ONLY on one-time legacy v0.1.x auto-pin migration (nil on normal pinned runtime fetches)
        let autoPinnedPositions: [PinnedAeroPosition]?
        /// Clear user-facing hint if this chain source has not been scanned/pinned in Settings yet
        let guidanceNote: String?
    }

    private enum SingleSourceOutcome: Sendable {
        case fresh(SourceFetchResult)
        case reusedStale(SourceFetchResult, RPCPoolError)
        case failed(AeroChainSource, Error)
    }

    private var pairDiscoveryCache: [String: PairCacheEntry] = [:]
    private var gaugeMetaCache: [String: DiscoveredGauge] = [:]
    private var lastSourceResults: [UUID: [UUID: SourceFetchResult]] = [:]
    private var lastKnownPriceUSD: [UUID: Double] = [:]
    private let discoveryTTL: TimeInterval = 600 // 10 min

    private static let stableSymbols: Set<String> = [
        "USDC", "USDT", "DAI", "USDS", "USDBC", "CRVUSD", "GHO", "LUSD", "FRAX", "PYUSD", "USDC.E"
    ]

    // MARK: - Config-Time Position Scanner (ONLY called when user clicks Scan in Settings, or once for legacy migration)

    /// 扫描指定链来源上该钱包已质押在 Gauge 中的全部 NFT 仓位，供用户在设置页勾选并持久化锁定
    func discoverStakedPositions(for source: AeroChainSource) async throws -> (positions: [DiscoveredStakedPosition], scannedGaugeCount: Int) {
        let account = try ABICodec.normalizeAddress(source.accountAddress)
        let positionManager = try ABICodec.normalizeAddress(source.positionManagerAddress)
        let mc3 = source.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MonitorItemConfig.canonicalMulticall3
            : source.multicall3Address

        var scanPool = source.rpcPool
        scanPool.requireMonotonicBlock = false
        scanPool.requestTimeoutSeconds = max(18, scanPool.requestTimeoutSeconds)

        // 1. Discover ALL (pool, gauge) pairs across the full factory (no 600 cap, lazy metadata!)
        let pairs = try await resolvePoolGaugePairs(
            poolConfig: scanPool,
            multicall3Address: mc3,
            clFactoryAddress: source.clFactoryAddress,
            specificGaugeAddress: source.specificGaugeAddress,
            forceDiscovery: false
        )
        guard !pairs.isEmpty else { return ([], 0) }

        let addrWord = try ABICodec.encodeAddressWord(account)
        var probeCalls: [Multicall3Call] = []
        probeCalls.reserveCapacity(pairs.count * 2)
        for p in pairs {
            probeCalls.append(Multicall3Call(target: p.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selStakedLength, words: [addrWord])))
            probeCalls.append(Multicall3Call(target: p.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddress, words: [addrWord])))
        }

        let probeOutcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: scanPool,
            multicall3Address: mc3,
            calls: probeCalls,
            blockTag: "latest",
            minBlockNumber: 0,
            expectedChainID: nil
        )
        let winnerClient = probeOutcome.winnerClient

        var activePairs: [(pair: PoolGaugePair, earnedDirect: Double?)] = []
        for (i, p) in pairs.enumerated() {
            let slen = probeOutcome.results[i * 2]
                .flatMap { try? ABICodec.words(from: $0).first }
                .map { Int(ABICodec.decodeUInt64(word: $0)) } ?? 0
            let earnDirect = probeOutcome.results[i * 2 + 1]
                .flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) }
            if slen > 0 {
                activePairs.append((p, earnDirect))
            }
        }
        guard !activePairs.isEmpty else { return ([], pairs.count) }

        // 2. Fetch pool/token metadata ONLY for active gauges
        let resolvedMeta = try await resolveMetadataForPairs(
            preferredClient: winnerClient,
            poolConfig: scanPool,
            multicall3Address: mc3,
            pairs: activePairs.map(\.pair)
        )
        let metaByPool = Dictionary(uniqueKeysWithValues: resolvedMeta.map { ($0.poolAddress.lowercased(), $0) })
        let activeGauges: [(gauge: DiscoveredGauge, earnedDirect: Double?)] = activePairs.compactMap { item in
            guard let g = metaByPool[item.pair.poolAddress.lowercased()] else { return nil }
            return (g, item.earnedDirect)
        }
        guard !activeGauges.isEmpty else { return ([], pairs.count) }

        var detailCalls: [Multicall3Call] = []
        for item in activeGauges {
            detailCalls.append(Multicall3Call(target: item.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selStakedValues, words: [addrWord])))
            detailCalls.append(Multicall3Call(target: item.gauge.poolAddress, callData: ABICodec.encodeCall(selector: ABICodec.selSlot0)))
        }
        let detailRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: winnerClient,
            pool: scanPool,
            multicall3Address: mc3,
            calls: detailCalls
        )

        var toQuery: [(gauge: DiscoveredGauge, earnedDirect: Double?, tokenCountInGauge: Int, tokenID: String, sqrtP: Double, currentTick: Int)] = []
        for (i, item) in activeGauges.enumerated() {
            let tids = (detailRes[i * 2].flatMap { try? ABICodec.decodeUInt256Array(hexResult: $0) }) ?? []
            var sqrtP = 0.0
            var tick = 0
            if let s0 = detailRes[i * 2 + 1], let w = try? ABICodec.words(from: s0), w.count >= 2 {
                sqrtP = ABICodec.decodeUInt256ToDouble(word: w[0]) / pow(2.0, 96.0)
                tick = ABICodec.decodeInt(word: w[1])
            }
            for tid in tids {
                toQuery.append((item.gauge, item.earnedDirect, tids.count, tid, sqrtP, tick))
            }
        }
        guard !toQuery.isEmpty else { return ([], pairs.count) }

        var posCalls: [Multicall3Call] = []
        for q in toQuery {
            let tidWord = try ABICodec.encodeDecimalUInt256Word(q.tokenID)
            posCalls.append(Multicall3Call(target: positionManager, callData: ABICodec.encodeCall(selector: ABICodec.selPositions, words: [tidWord])))
            let earnedArrData = try ABICodec.encodeEarnedSingleTokenArray(account: account, tokenID: q.tokenID)
            posCalls.append(Multicall3Call(target: q.gauge.gaugeAddress, callData: earnedArrData))
            posCalls.append(Multicall3Call(target: q.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
        }
        let posRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: winnerClient,
            pool: scanPool,
            multicall3Address: mc3,
            calls: posCalls
        )

        var discovered: [DiscoveredStakedPosition] = []
        for (idx, q) in toQuery.enumerated() {
            let posHex = posRes[idx * 3]
            let earnArrHex = posRes[idx * 3 + 1]
            let earnSingleHex = posRes[idx * 3 + 2]

            let geom = Self.computePositionGeometry(
                posHex: posHex,
                sqrtP: q.sqrtP,
                currentTick: q.currentTick,
                symbol0: q.gauge.symbol0,
                symbol1: q.gauge.symbol1,
                decimals0: q.gauge.decimals0,
                decimals1: q.gauge.decimals1
            )

            let usesArray: Bool
            let posEarned: Double
            if let hex = earnArrHex, let v = try? ABICodec.decodeUInt256Scaled(hexResult: hex, decimals: 18) {
                posEarned = v
                usesArray = true
            } else if let hex = earnSingleHex, let v = try? ABICodec.decodeUInt256Scaled(hexResult: hex, decimals: 18) {
                posEarned = v
                usesArray = false
            } else if q.tokenCountInGauge == 1, let direct = q.earnedDirect {
                posEarned = direct
                usesArray = true
            } else {
                posEarned = 0
                usesArray = true
            }

            discovered.append(DiscoveredStakedPosition(
                tokenID: q.tokenID,
                chainLabel: source.displayBadge,
                poolAddress: q.gauge.poolAddress,
                gaugeAddress: q.gauge.gaugeAddress,
                token0Symbol: q.gauge.symbol0,
                token1Symbol: q.gauge.symbol1,
                decimals0: q.gauge.decimals0,
                decimals1: q.gauge.decimals1,
                tickSpacing: q.gauge.tickSpacing,
                inRange: geom.inRange,
                liquidityUSD: geom.liquidityUSD,
                earnedReward: posEarned,
                usesArrayEarned: usesArray
            ))
        }

        discovered.sort { a, b in
            let la = a.liquidityUSD ?? -1
            let lb = b.liquidityUSD ?? -1
            if abs(la - lb) > 0.01 { return la > lb }
            return a.tokenID < b.tokenID
        }
        return (discovered, pairs.count)
    }

    // MARK: - Runtime Aggregated Fetch (ZERO Factory Scanning — Direct Pinned Multicall3!)

    func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot {
        let startTime = Date()
        let opts = config.aeroOptions
        let sources = config.resolvedAeroSources()
        let pricePool = opts.pricePool

        // Piggyback price lookup into the primary source's Multicall3 ONLY when using same-chain RPC
        // AND price call does not depend on the aggregated grandTotalAERO balance.
        let canPiggybackPrice = pricePool.poolType != .disabled
            && !pricePool.useIndependentRPC
            && (!pricePool.poolType.isQuoterMode || pricePool.quoteInputMode == .fixedAmount)

        let priorSourceMap = lastSourceResults[config.id] ?? [:]

        var outcomesByIndex: [Int: SingleSourceOutcome] = [:]
        await withTaskGroup(of: (Int, SingleSourceOutcome).self) { group in
            for (idx, source) in sources.enumerated() {
                let priorHead: ChainSourceHead? = {
                    if let h = lastSnapshot?.chainHeads.first(where: { $0.sourceID == source.id }) {
                        return h
                    }
                    if idx == 0, let last = lastSnapshot, last.monitorID == config.id {
                        return ChainSourceHead(
                            sourceID: source.id,
                            label: source.displayBadge,
                            chainID: last.chainID,
                            blockNumber: last.blockNumber,
                            blockTimestamp: last.blockTimestamp,
                            usedMulticall3: last.usedMulticall3,
                            usedRPCURL: last.usedRPCURL,
                            usedRPCLabel: last.usedRPCLabel,
                            latencyMs: last.latencyMs
                        )
                    }
                    return nil
                }()

                let priorCached = priorSourceMap[source.id]
                let piggybackPool: OnChainPricePoolConfig? = (idx == 0 && canPiggybackPrice) ? pricePool : nil

                group.addTask {
                    do {
                        let res = try await self.fetchSingleSource(
                            monitorID: config.id,
                            source: source,
                            mode: mode,
                            priorHead: priorHead,
                            priorCached: priorCached,
                            piggybackPricePool: piggybackPool
                        )
                        return (idx, .fresh(res))
                    } catch let poolErr as RPCPoolError {
                        if case .staleBlock = poolErr,
                           sources.count > 1,
                           let cached = priorCached {
                            return (idx, .reusedStale(cached, poolErr))
                        }
                        return (idx, .failed(source, poolErr))
                    } catch {
                        return (idx, .failed(source, error))
                    }
                }
            }

            for await (idx, outcome) in group {
                outcomesByIndex[idx] = outcome
            }
        }

        var orderedResults: [SourceFetchResult] = []
        var freshCount = 0
        var staleErrors: [RPCPoolError] = []
        var hardErrors: [(AeroChainSource, Error)] = []
        var partialWarnings: [String] = []
        var guidanceNotes: [String] = []
        var autoPinnedMap: [UUID: [PinnedAeroPosition]] = [:]

        for idx in 0..<sources.count {
            guard let outcome = outcomesByIndex[idx] else { continue }
            switch outcome {
            case .fresh(let res):
                freshCount += 1
                orderedResults.append(res)
                var map = lastSourceResults[config.id] ?? [:]
                map[res.source.id] = res
                lastSourceResults[config.id] = map
                if let autoPinned = res.autoPinnedPositions {
                    autoPinnedMap[res.source.id] = autoPinned
                }
                if let guide = res.guidanceNote {
                    guidanceNotes.append(guide)
                }
            case .reusedStale(let cached, let err):
                orderedResults.append(cached)
                staleErrors.append(err)
                if let guide = cached.guidanceNote {
                    guidanceNotes.append(guide)
                }
            case .failed(let src, let err):
                if let poolErr = err as? RPCPoolError, case .staleBlock = poolErr {
                    staleErrors.append(poolErr)
                } else {
                    hardErrors.append((src, err))
                    if let cached = priorSourceMap[src.id] {
                        orderedResults.append(cached)
                    }
                    partialWarnings.append("\(src.displayBadge) 同步失败：\(err.localizedDescription)")
                }
            }
        }

        if freshCount == 0 {
            if let firstHard = hardErrors.first {
                throw firstHard.1
            }
            if let firstStale = staleErrors.first {
                throw firstStale
            }
            throw RPCPoolError.allEndpointsFailed("未能获取到有效链上数据")
        }

        var totalEarned = 0.0
        var totalDeferred = 0.0
        var totalLiquidityUSD = 0.0
        var hasLiquidityUSD = false
        var anyOutOfRange = false
        var allPositions: [AeroPositionDetail] = []
        var chainHeads: [ChainSourceHead] = []
        var totalDailyAero = 0.0
        var hasDailyAero = false
        var inlinePriceUSD: Double? = nil

        for r in orderedResults {
            totalEarned += r.earned
            totalDeferred += r.deferred
            if r.hasLiquidityUSD {
                totalLiquidityUSD += r.liquidityUSD
                hasLiquidityUSD = true
            }
            if r.anyOutOfRange {
                anyOutOfRange = true
            }
            allPositions.append(contentsOf: r.positions)
            chainHeads.append(r.chainHead)
            if let d = r.dailyAeroRate, d > 0 {
                totalDailyAero += d
                hasDailyAero = true
            }
            if inlinePriceUSD == nil, let p = r.inlinePriceUSD {
                inlinePriceUSD = p
            }
        }

        let grandTotalAERO = totalEarned + totalDeferred
        let symbol = opts.rewardSymbol.isEmpty ? "AERO" : opts.rewardSymbol

        let aeroPriceUSD: Double?
        if pricePool.poolType == .disabled {
            aeroPriceUSD = nil
        } else if let inlinePriceUSD, canPiggybackPrice {
            aeroPriceUSD = inlinePriceUSD
            lastKnownPriceUSD[config.id] = inlinePriceUSD
        } else {
            let fetched = await fetchStandalonePriceUSD(
                pricePool: pricePool,
                fallbackRPCPool: config.rpcPool,
                fallbackMulticall3: config.multicall3Address,
                actualBalance: grandTotalAERO
            )
            if let fetched {
                aeroPriceUSD = fetched
                lastKnownPriceUSD[config.id] = fetched
            } else {
                aeroPriceUSD = lastKnownPriceUSD[config.id]
            }
        }

        let totalUSD = aeroPriceUSD.map { grandTotalAERO * $0 }
        let dailyAeroValue: Double? = hasDailyAero ? totalDailyAero : nil

        var dailyRateText: String? = nil
        var estimatedAPR: Double? = nil
        if let dailyAeroValue, dailyAeroValue > 0 {
            if let p = aeroPriceUSD {
                let usdPerDay = dailyAeroValue * p
                dailyRateText = "+\(NumberFormatterUtil.formatToken(dailyAeroValue, maxDecimals: 2)) \(symbol)/天 · ~\(NumberFormatterUtil.formatUSD(usdPerDay))/天"
                if hasLiquidityUSD && totalLiquidityUSD > 10 {
                    estimatedAPR = (usdPerDay * 365.0 / totalLiquidityUSD) * 100.0
                }
            } else {
                dailyRateText = "+\(NumberFormatterUtil.formatToken(dailyAeroValue, maxDecimals: 2)) \(symbol)/天"
            }
        }

        let statusBarText = config.statusBarDisplay.format(
            amount: grandTotalAERO,
            symbol: symbol,
            usd: totalUSD,
            dailyAmount: dailyAeroValue,
            aprPercent: estimatedAPR
        )

        let priceLabel = pricePool.displayLabelWithQuoteHint(actualBalance: grandTotalAERO, tokenSymbol: symbol)
        let priceSummary: String? = pricePool.poolType == .disabled
            ? nil
            : "\(priceLabel) (\(pricePool.shortIdentifier))"

        var metrics: [KeyMetric] = []
        let positionSecondary = chainHeads.count > 1
            ? "\(allPositions.count) 个已锁定仓位 · \(chainHeads.count) 条链"
            : "\(allPositions.count) 个已锁定仓位"
        if hasLiquidityUSD {
            metrics.append(KeyMetric(
                label: "质押流动性",
                value: NumberFormatterUtil.formatUSD(totalLiquidityUSD),
                secondary: positionSecondary
            ))
        } else {
            metrics.append(KeyMetric(
                label: "已锁定仓位",
                value: "\(allPositions.count)",
                secondary: chainHeads.count > 1 ? "\(chainHeads.count) 条链" : nil
            ))
        }
        if let aeroPriceUSD {
            metrics.append(KeyMetric(
                label: "\(symbol) 链上价",
                value: "\(NumberFormatterUtil.formatUSD(aeroPriceUSD)) (\(pricePool.quoteSymbol))",
                secondary: priceLabel
            ))
        }
        if totalDeferred > 0 {
            metrics.append(KeyMetric(
                label: "延迟发放",
                value: "\(NumberFormatterUtil.formatToken(totalDeferred)) \(symbol)",
                secondary: "deferred"
            ))
        }
        if let estimatedAPR {
            metrics.append(KeyMetric(
                label: "实时估算 APR",
                value: String(format: "%.1f%%", estimatedAPR),
                secondary: "近 10 分钟链上产出"
            ))
        }

        let primaryRes = orderedResults[0]
        let finalNote: String? = {
            var notes: [String] = []
            if !partialWarnings.isEmpty {
                notes.append("⚠ " + partialWarnings.joined(separator: "；"))
            }
            if !guidanceNotes.isEmpty {
                notes.append(guidanceNotes.joined(separator: "；"))
            } else if allPositions.isEmpty {
                notes.append("尚未锁定任何质押仓位，请前往「配置 → 仓位与链」点击「扫描链上仓位」并勾选。")
            }
            return notes.isEmpty ? nil : notes.joined(separator: "\n")
        }()

        return MonitorSnapshot(
            monitorID: config.id,
            fetchedAt: Date(),
            blockNumber: primaryRes.chainHead.blockNumber,
            blockTimestamp: primaryRes.chainHead.blockTimestamp,
            chainID: primaryRes.chainHead.chainID,
            usedMulticall3: primaryRes.chainHead.usedMulticall3,
            usedRPCURL: primaryRes.usedRPCURL,
            usedRPCLabel: primaryRes.chainHead.usedRPCLabel,
            latencyMs: Int(Date().timeIntervalSince(startTime) * 1000),
            rawPrimaryAmount: grandTotalAERO,
            rawPrimarySymbol: symbol,
            rawUSDValue: totalUSD,
            rawDailyAmount: dailyAeroValue,
            statusBarText: statusBarText,
            statusBarBadgeWarning: anyOutOfRange,
            hasPartialSyncWarning: !partialWarnings.isEmpty,
            heroTitle: "待领 \(symbol) 奖励",
            heroPrimaryValue: "\(NumberFormatterUtil.formatToken(grandTotalAERO)) \(symbol)",
            heroSecondaryValue: totalUSD.map { "≈ \(NumberFormatterUtil.formatUSD($0))" },
            dailyRateText: dailyRateText,
            estimatedAPRPercent: estimatedAPR,
            priceSourceSummary: priceSummary,
            metrics: metrics,
            aeroPositions: allPositions,
            chainHeads: chainHeads,
            autoPinnedBySourceID: autoPinnedMap,
            note: finalNote
        )
    }

    // MARK: - Cross-Chain / Standalone On-Chain Price Fetch

    private func fetchStandalonePriceUSD(
        pricePool: OnChainPricePoolConfig,
        fallbackRPCPool: RPCPoolConfig,
        fallbackMulticall3: String,
        actualBalance: Double?
    ) async -> Double? {
        guard let pCall = ABICodec.pricePoolCall(for: pricePool, actualBalance: actualBalance) else {
            return nil
        }
        var targetPool: RPCPoolConfig
        let mc3: String
        if pricePool.useIndependentRPC {
            targetPool = pricePool.customRPCPool ?? .defaultBase()
            mc3 = pricePool.customMulticall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? MonitorItemConfig.canonicalMulticall3
                : pricePool.customMulticall3Address
        } else {
            targetPool = fallbackRPCPool
            mc3 = fallbackMulticall3.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? MonitorItemConfig.canonicalMulticall3
                : fallbackMulticall3
        }
        targetPool.requireMonotonicBlock = false

        guard let outcome = try? await RPCPoolClient.shared.executeMulticallWithHead(
            pool: targetPool,
            multicall3Address: mc3,
            calls: [pCall],
            blockTag: "latest",
            minBlockNumber: 0,
            expectedChainID: nil
        ), let hex = outcome.results.first ?? nil else {
            return nil
        }
        return ABICodec.decodePricePoolUSD(hexResult: hex, pool: pricePool, actualBalance: actualBalance)
    }

    // MARK: - Single Source Direct Pinned Fetch (3-State Machine)

    private func fetchSingleSource(
        monitorID: UUID,
        source: AeroChainSource,
        mode: FetchMode,
        priorHead: ChainSourceHead?,
        priorCached: SourceFetchResult?,
        piggybackPricePool: OnChainPricePoolConfig?
    ) async throws -> SourceFetchResult {
        let account = try ABICodec.normalizeAddress(source.accountAddress)
        let minBlock = priorHead?.blockNumber ?? 0
        let expectedChain = priorHead?.chainID

        // Resolve which pinned positions to query:
        // State 1: Already pinned in config.json -> ZERO factory scanning ever!
        // State 2: Explicitly scanned/created without pinned positions -> ZERO factory scanning, show guidance!
        // State 3: Legacy v0.1.x upgrade (hasCompletedPositionScan == false) -> auto-discover ONCE & return for persistence!
        let pinned: [PinnedAeroPosition]
        var newlyAutoPinned: [PinnedAeroPosition]? = nil

        if !source.pinnedPositions.isEmpty {
            pinned = source.pinnedPositions
        } else if !source.hasCompletedPositionScan {
            let (discovered, _) = try await discoverStakedPositions(for: source)
            let selectedSet = Set(
                source.selectedTokenIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            let filtered = selectedSet.isEmpty
                ? discovered
                : discovered.filter { selectedSet.contains($0.tokenID) }
            pinned = filtered.map { $0.toPinnedPosition() }
            newlyAutoPinned = pinned
        } else {
            // State 2: Unpinned new source -> do NOT scan factory at runtime!
            return try await fetchUnpinnedHeadOnly(
                monitorID: monitorID,
                source: source,
                account: account,
                piggybackPricePool: piggybackPricePool,
                minBlock: minBlock,
                expectedChain: expectedChain,
                autoPinned: nil,
                guidance: "「\(source.displayBadge)」尚未扫描锁定仓位，请前往「配置 → 仓位与链」点击「扫描链上仓位」并勾选。"
            )
        }

        if pinned.isEmpty {
            return try await fetchUnpinnedHeadOnly(
                monitorID: monitorID,
                source: source,
                account: account,
                piggybackPricePool: piggybackPricePool,
                minBlock: minBlock,
                expectedChain: expectedChain,
                autoPinned: newlyAutoPinned,
                guidance: "「\(source.displayBadge)」未发现已质押 NFT 仓位，可在「配置 → 仓位与链」中随时重新扫描。"
            )
        }

        let pinnedKey = pinned.map(\.id).sorted().joined(separator: ",")
        let sourceKey = "\(monitorID.uuidString)|\(source.id.uuidString)|\(source.rpcPool.cacheIdentity)|\(account)|\(pinnedKey)"

        if mode == .lightweight,
           newlyAutoPinned == nil,
           let priorCached,
           priorCached.sourceKey == sourceKey {
            return try await fetchPinnedLightweight(
                sourceKey: sourceKey,
                source: source,
                account: account,
                pinned: pinned,
                prior: priorCached,
                piggybackPricePool: piggybackPricePool,
                minBlock: minBlock,
                expectedChain: expectedChain
            )
        }

        return try await fetchPinnedFull(
            sourceKey: sourceKey,
            source: source,
            account: account,
            pinned: pinned,
            piggybackPricePool: piggybackPricePool,
            minBlock: minBlock,
            expectedChain: expectedChain,
            autoPinned: newlyAutoPinned
        )
    }

    private func fetchUnpinnedHeadOnly(
        monitorID: UUID,
        source: AeroChainSource,
        account: String,
        piggybackPricePool: OnChainPricePoolConfig?,
        minBlock: UInt64,
        expectedChain: UInt64?,
        autoPinned: [PinnedAeroPosition]?,
        guidance: String
    ) async throws -> SourceFetchResult {
        let mc3 = source.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MonitorItemConfig.canonicalMulticall3
            : source.multicall3Address

        var calls: [Multicall3Call] = []
        if let pPool = piggybackPricePool, let pCall = ABICodec.pricePoolCall(for: pPool) {
            calls.append(pCall)
        }
        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: source.rpcPool,
            multicall3Address: mc3,
            calls: calls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let inlinePrice = piggybackPricePool.flatMap { pPool in
            outcome.results.first.flatMap { ABICodec.decodePricePoolUSD(hexResult: $0, pool: pPool) }
        }
        let head = outcome.head
        let chainHead = ChainSourceHead(
            sourceID: source.id,
            label: source.displayBadge,
            chainID: head.chainID,
            blockNumber: head.blockNumber,
            blockTimestamp: head.blockTimestamp,
            usedMulticall3: head.usedMulticall3,
            usedRPCURL: outcome.winner.url,
            usedRPCLabel: outcome.winner.displayLabel,
            latencyMs: outcome.latencyMs
        )
        return SourceFetchResult(
            sourceKey: "\(monitorID.uuidString)|\(source.id.uuidString)|\(account)|empty",
            source: source,
            chainHead: chainHead,
            usedRPCURL: outcome.winner.url,
            earned: 0,
            deferred: 0,
            liquidityUSD: 0,
            hasLiquidityUSD: false,
            anyOutOfRange: false,
            positions: [],
            dailyAeroRate: nil,
            inlinePriceUSD: inlinePrice,
            latencyMs: outcome.latencyMs,
            autoPinnedPositions: autoPinned,
            guidanceNote: guidance
        )
    }

    // MARK: - Ultra-Fast Lightweight Pinned Tick (1 tiny atomic Multicall3!)

    private func fetchPinnedLightweight(
        sourceKey: String,
        source: AeroChainSource,
        account: String,
        pinned: [PinnedAeroPosition],
        prior: SourceFetchResult,
        piggybackPricePool: OnChainPricePoolConfig?,
        minBlock: UInt64,
        expectedChain: UInt64?
    ) async throws -> SourceFetchResult {
        let addrWord = try ABICodec.encodeAddressWord(account)
        let mc3 = source.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MonitorItemConfig.canonicalMulticall3
            : source.multicall3Address

        var calls: [Multicall3Call] = []
        for p in pinned {
            if p.usesArrayEarned {
                let data = try ABICodec.encodeEarnedSingleTokenArray(account: account, tokenID: p.tokenID)
                calls.append(Multicall3Call(target: p.gaugeAddress, callData: data))
            } else {
                let tidWord = try ABICodec.encodeDecimalUInt256Word(p.tokenID)
                calls.append(Multicall3Call(target: p.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
            }
        }

        let uniqueGauges = Array(Set(pinned.map { $0.gaugeAddress.lowercased() })).sorted()
        let deferredStartIdx = calls.count
        for g in uniqueGauges {
            calls.append(Multicall3Call(target: g, callData: ABICodec.encodeCall(selector: ABICodec.selDeferredEmissions, words: [addrWord])))
        }

        let priceCallIndex: Int?
        if let pPool = piggybackPricePool, let pCall = ABICodec.pricePoolCall(for: pPool) {
            priceCallIndex = calls.count
            calls.append(pCall)
        } else {
            priceCallIndex = nil
        }

        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: source.rpcPool,
            multicall3Address: mc3,
            calls: calls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = outcome.head
        let res = outcome.results

        var totalEarned = 0.0
        var perTokenEarned: [String: Double] = [:]
        for (i, p) in pinned.enumerated() {
            let v = res[i].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
            totalEarned += v
            perTokenEarned[p.id] = v
        }

        var totalDeferred = 0.0
        for (i, _) in uniqueGauges.enumerated() {
            let defe = res[deferredStartIdx + i].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
            totalDeferred += defe
        }

        let inlinePrice = priceCallIndex.flatMap { i in
            piggybackPricePool.flatMap { ABICodec.decodePricePoolUSD(hexResult: res[i], pool: $0) }
        }

        let updatedPositions = prior.positions.map { pos -> AeroPositionDetail in
            let key = "\(pos.gaugeAddress.lowercased())-\(pos.tokenID)"
            if let freshEarned = perTokenEarned[key] {
                return AeroPositionDetail(
                    chainID: pos.chainID,
                    chainLabel: pos.chainLabel,
                    tokenID: pos.tokenID,
                    poolAddress: pos.poolAddress,
                    gaugeAddress: pos.gaugeAddress,
                    token0Symbol: pos.token0Symbol,
                    token1Symbol: pos.token1Symbol,
                    tickSpacing: pos.tickSpacing,
                    tickLower: pos.tickLower,
                    tickUpper: pos.tickUpper,
                    currentTick: pos.currentTick,
                    inRange: pos.inRange,
                    amount0: pos.amount0,
                    amount1: pos.amount1,
                    liquidityUSD: pos.liquidityUSD,
                    priceUnitLabel: pos.priceUnitLabel,
                    currentPrice: pos.currentPrice,
                    rangeMinPrice: pos.rangeMinPrice,
                    rangeMaxPrice: pos.rangeMaxPrice,
                    earnedReward: freshEarned,
                    deferredReward: prior.positions.count == 1 ? totalDeferred : pos.deferredReward
                )
            }
            return pos
        }

        let chainHead = ChainSourceHead(
            sourceID: source.id,
            label: source.displayBadge,
            chainID: head.chainID,
            blockNumber: head.blockNumber,
            blockTimestamp: head.blockTimestamp,
            usedMulticall3: head.usedMulticall3,
            usedRPCURL: outcome.winner.url,
            usedRPCLabel: outcome.winner.displayLabel,
            latencyMs: outcome.latencyMs
        )

        return SourceFetchResult(
            sourceKey: sourceKey,
            source: source,
            chainHead: chainHead,
            usedRPCURL: outcome.winner.url,
            earned: totalEarned,
            deferred: totalDeferred,
            liquidityUSD: prior.liquidityUSD,
            hasLiquidityUSD: prior.hasLiquidityUSD,
            anyOutOfRange: prior.anyOutOfRange,
            positions: updatedPositions,
            dailyAeroRate: prior.dailyAeroRate,
            inlinePriceUSD: inlinePrice,
            latencyMs: outcome.latencyMs,
            autoPinnedPositions: nil,
            guidanceNote: nil
        )
    }

    // MARK: - Ultra-Fast Direct Pinned Full Refresh (1 atomic Multicall3 + 10-min lookback, ZERO factory scans!)

    private func fetchPinnedFull(
        sourceKey: String,
        source: AeroChainSource,
        account: String,
        pinned: [PinnedAeroPosition],
        piggybackPricePool: OnChainPricePoolConfig?,
        minBlock: UInt64,
        expectedChain: UInt64?,
        autoPinned: [PinnedAeroPosition]?
    ) async throws -> SourceFetchResult {
        let startTime = Date()
        let positionManager = try ABICodec.normalizeAddress(source.positionManagerAddress)
        let mc3 = source.multicall3Address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MonitorItemConfig.canonicalMulticall3
            : source.multicall3Address
        let addrWord = try ABICodec.encodeAddressWord(account)

        let uniquePools = Array(Set(pinned.map { $0.poolAddress.lowercased() })).sorted()
        let uniqueGauges = Array(Set(pinned.map { $0.gaugeAddress.lowercased() })).sorted()

        var calls: [Multicall3Call] = []
        // A) pool.slot0() for each unique pinned pool
        for poolAddr in uniquePools {
            calls.append(Multicall3Call(target: poolAddr, callData: ABICodec.encodeCall(selector: ABICodec.selSlot0)))
        }
        // B) positions(tokenID) + earned(account, [tokenID]) + earned(account, tokenID) for each pinned NFT
        let posStartIdx = calls.count
        for p in pinned {
            let tidWord = try ABICodec.encodeDecimalUInt256Word(p.tokenID)
            calls.append(Multicall3Call(target: positionManager, callData: ABICodec.encodeCall(selector: ABICodec.selPositions, words: [tidWord])))
            if p.usesArrayEarned {
                let data = try ABICodec.encodeEarnedSingleTokenArray(account: account, tokenID: p.tokenID)
                calls.append(Multicall3Call(target: p.gaugeAddress, callData: data))
            } else {
                calls.append(Multicall3Call(target: p.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
            }
        }
        // C) deferredEmissions(account) per unique gauge
        let deferredStartIdx = calls.count
        for gAddr in uniqueGauges {
            calls.append(Multicall3Call(target: gAddr, callData: ABICodec.encodeCall(selector: ABICodec.selDeferredEmissions, words: [addrWord])))
        }
        // D) Optional piggybacked same-chain price call
        let priceCallIndex: Int?
        if let pPool = piggybackPricePool, let pCall = ABICodec.pricePoolCall(for: pPool) {
            priceCallIndex = calls.count
            calls.append(pCall)
        } else {
            priceCallIndex = nil
        }

        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: source.rpcPool,
            multicall3Address: mc3,
            calls: calls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = outcome.head
        let res = outcome.results
        let winnerClient = outcome.winnerClient

        var poolSlot0: [String: (sqrtP: Double, tick: Int)] = [:]
        for (i, poolAddr) in uniquePools.enumerated() {
            var sqrtP = 0.0
            var tick = 0
            if let s0 = res[i], let w = try? ABICodec.words(from: s0), w.count >= 2 {
                sqrtP = ABICodec.decodeUInt256ToDouble(word: w[0]) / pow(2.0, 96.0)
                tick = ABICodec.decodeInt(word: w[1])
            }
            poolSlot0[poolAddr] = (sqrtP, tick)
        }

        var gaugeDeferred: [String: Double] = [:]
        var totalDeferred = 0.0
        for (i, gAddr) in uniqueGauges.enumerated() {
            let defe = res[deferredStartIdx + i].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
            gaugeDeferred[gAddr] = defe
            totalDeferred += defe
        }

        let inlinePriceUSD = priceCallIndex.flatMap { i in
            piggybackPricePool.flatMap { ABICodec.decodePricePoolUSD(hexResult: res[i], pool: $0) }
        }

        var positions: [AeroPositionDetail] = []
        var totalEarned = 0.0
        var totalLiquidityUSD = 0.0
        var hasLiquidityUSD = false
        var anyOutOfRange = false

        for (i, p) in pinned.enumerated() {
            let posHex = res[posStartIdx + i * 2]
            let earnHex = res[posStartIdx + i * 2 + 1]
            let slot = poolSlot0[p.poolAddress.lowercased()] ?? (0, 0)

            let geom = Self.computePositionGeometry(
                posHex: posHex,
                sqrtP: slot.sqrtP,
                currentTick: slot.tick,
                symbol0: p.token0Symbol,
                symbol1: p.token1Symbol,
                decimals0: p.decimals0,
                decimals1: p.decimals1
            )
            if geom.hasLiquidity && !geom.inRange {
                anyOutOfRange = true
            }
            if let liqUSD = geom.liquidityUSD {
                totalLiquidityUSD += liqUSD
                hasLiquidityUSD = true
            }

            let posEarned = earnHex.flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
            totalEarned += posEarned

            let sameGaugeCount = pinned.filter { $0.gaugeAddress.caseInsensitiveCompare(p.gaugeAddress) == .orderedSame }.count
            positions.append(AeroPositionDetail(
                chainID: head.chainID,
                chainLabel: source.displayBadge,
                tokenID: p.tokenID,
                poolAddress: p.poolAddress,
                gaugeAddress: p.gaugeAddress,
                token0Symbol: p.token0Symbol,
                token1Symbol: p.token1Symbol,
                tickSpacing: p.tickSpacing,
                tickLower: geom.tickLower,
                tickUpper: geom.tickUpper,
                currentTick: slot.tick,
                inRange: geom.inRange,
                amount0: geom.amount0,
                amount1: geom.amount1,
                liquidityUSD: geom.liquidityUSD,
                priceUnitLabel: geom.priceUnitLabel,
                currentPrice: geom.currentPrice,
                rangeMinPrice: geom.rangeMinPrice,
                rangeMaxPrice: geom.rangeMaxPrice,
                earnedReward: posEarned,
                deferredReward: sameGaugeCount == 1 ? (gaugeDeferred[p.gaugeAddress.lowercased()] ?? 0) : 0
            ))
        }

        // 10-min on-chain lookback directly on the pinned tokenIDs (only 1 call per pinned position!)
        let lookbackBlocks: UInt64 = (head.chainID == 8453) ? 300 : 50
        var dailyAeroRate: Double? = nil
        if head.blockNumber > lookbackBlocks {
            let pastTag = "0x" + String(head.blockNumber - lookbackBlocks, radix: 16)
            var histCalls: [Multicall3Call] = []
            for p in pinned {
                if p.usesArrayEarned {
                    if let data = try? ABICodec.encodeEarnedSingleTokenArray(account: account, tokenID: p.tokenID) {
                        histCalls.append(Multicall3Call(target: p.gaugeAddress, callData: data))
                    }
                } else {
                    if let tidWord = try? ABICodec.encodeDecimalUInt256Word(p.tokenID) {
                        histCalls.append(Multicall3Call(target: p.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
                    }
                }
            }
            if !histCalls.isEmpty,
               let (pastHead, histRes) = try? await winnerClient.multicall3WithHead(histCalls, blockTag: pastTag),
               head.blockTimestamp > pastHead.blockTimestamp,
               histRes.allSatisfy({ $0 != nil }) {
                var sumPast = 0.0
                var ok = true
                for h in histRes {
                    if let hex = h, let v = try? ABICodec.decodeUInt256Scaled(hexResult: hex, decimals: 18) {
                        sumPast += v
                    } else {
                        ok = false
                        break
                    }
                }
                let dt = head.blockTimestamp - pastHead.blockTimestamp
                if ok && dt >= 30 {
                    let delta = totalEarned - sumPast
                    if delta > 0 {
                        dailyAeroRate = delta * (86400.0 / dt)
                    }
                }
            }
        }

        let latencyMs = Int(Date().timeIntervalSince(startTime) * 1000)
        let chainHead = ChainSourceHead(
            sourceID: source.id,
            label: source.displayBadge,
            chainID: head.chainID,
            blockNumber: head.blockNumber,
            blockTimestamp: head.blockTimestamp,
            usedMulticall3: head.usedMulticall3,
            usedRPCURL: outcome.winner.url,
            usedRPCLabel: outcome.winner.displayLabel,
            latencyMs: latencyMs
        )

        return SourceFetchResult(
            sourceKey: sourceKey,
            source: source,
            chainHead: chainHead,
            usedRPCURL: outcome.winner.url,
            earned: totalEarned,
            deferred: totalDeferred,
            liquidityUSD: totalLiquidityUSD,
            hasLiquidityUSD: hasLiquidityUSD,
            anyOutOfRange: anyOutOfRange,
            positions: positions,
            dailyAeroRate: dailyAeroRate,
            inlinePriceUSD: inlinePriceUSD,
            latencyMs: latencyMs,
            autoPinnedPositions: autoPinned,
            guidanceNote: nil
        )
    }

    // MARK: - CL Position Geometry Helper

    private struct PositionGeometry {
        let tickLower: Int
        let tickUpper: Int
        let hasLiquidity: Bool
        let inRange: Bool
        let amount0: Double
        let amount1: Double
        let liquidityUSD: Double?
        let priceUnitLabel: String
        let currentPrice: Double
        let rangeMinPrice: Double
        let rangeMaxPrice: Double
    }

    private static func computePositionGeometry(
        posHex: String?,
        sqrtP: Double,
        currentTick: Int,
        symbol0: String,
        symbol1: String,
        decimals0: Int,
        decimals1: Int
    ) -> PositionGeometry {
        var tickLower = 0
        var tickUpper = 0
        var liquidity = 0.0
        if let posHex, let w = try? ABICodec.words(from: posHex), w.count >= 8 {
            tickLower = ABICodec.decodeInt(word: w[5])
            tickUpper = ABICodec.decodeInt(word: w[6])
            liquidity = ABICodec.decodeUInt256ToDouble(word: w[7])
        }

        let hasLiquidity = liquidity > 0
        let inRange = hasLiquidity && currentTick >= tickLower && currentTick < tickUpper

        let sqrtA = pow(1.0001, Double(tickLower) / 2.0)
        let sqrtB = pow(1.0001, Double(tickUpper) / 2.0)

        let raw0: Double
        let raw1: Double
        if sqrtP <= 0 || liquidity <= 0 {
            raw0 = 0; raw1 = 0
        } else if sqrtP <= sqrtA {
            raw0 = liquidity * (1.0 / sqrtA - 1.0 / sqrtB)
            raw1 = 0
        } else if sqrtP >= sqrtB {
            raw0 = 0
            raw1 = liquidity * (sqrtB - sqrtA)
        } else {
            raw0 = liquidity * (1.0 / sqrtP - 1.0 / sqrtB)
            raw1 = liquidity * (sqrtP - sqrtA)
        }

        let amt0 = raw0 / pow(10.0, Double(decimals0))
        let amt1 = raw1 / pow(10.0, Double(decimals1))

        let scale = pow(10.0, Double(decimals0 - decimals1))
        let p1Per0 = (sqrtP * sqrtP) * scale
        let pLower1Per0 = pow(1.0001, Double(tickLower)) * scale
        let pUpper1Per0 = pow(1.0001, Double(tickUpper)) * scale

        let t0IsStable = stableSymbols.contains(symbol0.uppercased())
        let t1IsStable = stableSymbols.contains(symbol1.uppercased())

        let priceUnitLabel: String
        let currentPrice: Double
        let rangeMin: Double
        let rangeMax: Double
        var liqUSD: Double? = nil

        if t0IsStable && !t1IsStable && p1Per0 > 0 {
            priceUnitLabel = "\(symbol0)/\(symbol1)"
            currentPrice = 1.0 / p1Per0
            let a = 1.0 / pUpper1Per0
            let b = 1.0 / pLower1Per0
            rangeMin = min(a, b)
            rangeMax = max(a, b)
            liqUSD = amt0 + amt1 * currentPrice
        } else if t1IsStable && !t0IsStable {
            priceUnitLabel = "\(symbol1)/\(symbol0)"
            currentPrice = p1Per0
            rangeMin = min(pLower1Per0, pUpper1Per0)
            rangeMax = max(pLower1Per0, pUpper1Per0)
            liqUSD = amt0 * currentPrice + amt1
        } else {
            priceUnitLabel = "\(symbol1)/\(symbol0)"
            currentPrice = p1Per0
            rangeMin = min(pLower1Per0, pUpper1Per0)
            rangeMax = max(pLower1Per0, pUpper1Per0)
        }

        return PositionGeometry(
            tickLower: tickLower,
            tickUpper: tickUpper,
            hasLiquidity: hasLiquidity,
            inRange: inRange,
            amount0: amt0,
            amount1: amt1,
            liquidityUSD: liqUSD,
            priceUnitLabel: priceUnitLabel,
            currentPrice: currentPrice,
            rangeMinPrice: rangeMin,
            rangeMaxPrice: rangeMax
        )
    }

    // MARK: - Discovery via Multi-RPC Multicall3 (Config-Time Full-Factory + Lazy Metadata)

    private func resolvePoolGaugePairs(
        poolConfig: RPCPoolConfig,
        multicall3Address: String,
        clFactoryAddress: String,
        specificGaugeAddress: String,
        forceDiscovery: Bool
    ) async throws -> [PoolGaugePair] {
        let specificGauge = specificGaugeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !specificGauge.isEmpty {
            let gaugeAddr = try ABICodec.normalizeAddress(specificGauge)
            let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
                pool: poolConfig,
                multicall3Address: multicall3Address,
                calls: [Multicall3Call(target: gaugeAddr, callData: ABICodec.encodeCall(selector: ABICodec.selPool))]
            )
            guard let poolHex = outcome.results[0] else {
                throw RPCError.invalidResponse("无法读取指定 Gauge 的 pool() 地址")
            }
            let poolAddr = ABICodec.decodeAddress(word: try ABICodec.words(from: poolHex)[0])
            return [PoolGaugePair(poolAddress: poolAddr, gaugeAddress: gaugeAddr)]
        }

        let factoryAddr = try ABICodec.normalizeAddress(clFactoryAddress)
        let cacheKey = "\(poolConfig.cacheIdentity)|\(factoryAddr.lowercased())"
        if !forceDiscovery, let cached = pairDiscoveryCache[cacheKey], Date().timeIntervalSince(cached.fetchedAt) < discoveryTTL {
            return cached.pairs
        }

        let lenOutcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: [Multicall3Call(target: factoryAddr, callData: ABICodec.encodeCall(selector: ABICodec.selAllPoolsLength))]
        )
        guard let lenHex = lenOutcome.results[0] else { return [] }
        let totalPools = Int(ABICodec.decodeUInt64(word: try ABICodec.words(from: lenHex)[0]))
        guard totalPools > 0 else { return [] }

        let cap = min(totalPools, 10_000)
        let poolCalls = (0..<cap).map { idx in
            Multicall3Call(target: factoryAddr, callData: ABICodec.encodeCall(selector: ABICodec.selAllPools, words: [ABICodec.encodeUInt64Word(UInt64(idx))]))
        }
        let poolRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: lenOutcome.winnerClient,
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: poolCalls
        )
        let pools: [String] = poolRes.compactMap { hex in
            guard let hex, let w = try? ABICodec.words(from: hex).first else { return nil }
            let addr = ABICodec.decodeAddress(word: w)
            return ABICodec.isZeroAddress(addr) ? nil : addr
        }

        let gaugeCalls = pools.map { Multicall3Call(target: $0, callData: ABICodec.encodeCall(selector: ABICodec.selGauge)) }
        let gaugeRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: lenOutcome.winnerClient,
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: gaugeCalls
        )

        var pairs: [PoolGaugePair] = []
        pairs.reserveCapacity(pools.count)
        for (p, gHex) in zip(pools, gaugeRes) {
            guard let gHex, let w = try? ABICodec.words(from: gHex).first else { continue }
            let gAddr = ABICodec.decodeAddress(word: w)
            if !ABICodec.isZeroAddress(gAddr) {
                pairs.append(PoolGaugePair(poolAddress: p, gaugeAddress: gAddr))
            }
        }

        pairDiscoveryCache[cacheKey] = PairCacheEntry(fetchedAt: Date(), pairs: pairs)
        return pairs
    }

    private func resolveMetadataForPairs(
        preferredClient: EthereumRPC,
        poolConfig: RPCPoolConfig,
        multicall3Address: String,
        pairs: [PoolGaugePair]
    ) async throws -> [DiscoveredGauge] {
        guard !pairs.isEmpty else { return [] }

        let poolPrefix = poolConfig.cacheIdentity
        var missing: [PoolGaugePair] = []
        for p in pairs {
            let key = "\(poolPrefix)|\(p.poolAddress.lowercased())"
            if gaugeMetaCache[key] == nil {
                missing.append(p)
            }
        }

        if !missing.isEmpty {
            let fetched = try await fetchMetadataForPoolGauges(
                preferredClient: preferredClient,
                poolConfig: poolConfig,
                multicall3Address: multicall3Address,
                pairs: missing.map { ($0.poolAddress, $0.gaugeAddress) }
            )
            for g in fetched {
                gaugeMetaCache["\(poolPrefix)|\(g.poolAddress.lowercased())"] = g
            }
        }

        return pairs.compactMap { gaugeMetaCache["\(poolPrefix)|\($0.poolAddress.lowercased())"] }
    }

    private func fetchMetadataForPoolGauges(
        preferredClient: EthereumRPC,
        poolConfig: RPCPoolConfig,
        multicall3Address: String,
        pairs: [(String, String)]
    ) async throws -> [DiscoveredGauge] {
        guard !pairs.isEmpty else { return [] }
        var poolMetaCalls: [Multicall3Call] = []
        for (p, _) in pairs {
            poolMetaCalls.append(Multicall3Call(target: p, callData: ABICodec.encodeCall(selector: ABICodec.selToken0)))
            poolMetaCalls.append(Multicall3Call(target: p, callData: ABICodec.encodeCall(selector: ABICodec.selToken1)))
            poolMetaCalls.append(Multicall3Call(target: p, callData: ABICodec.encodeCall(selector: ABICodec.selTickSpacing)))
        }
        let metaRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: preferredClient,
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: poolMetaCalls
        )

        var rawEntries: [(pool: String, gauge: String, t0: String, t1: String, ts: Int)] = []
        var uniqueTokens = Set<String>()
        for (i, (p, g)) in pairs.enumerated() {
            guard let t0Hex = metaRes[i * 3], let t1Hex = metaRes[i * 3 + 1],
                  let t0W = try? ABICodec.words(from: t0Hex).first,
                  let t1W = try? ABICodec.words(from: t1Hex).first else { continue }
            let t0 = ABICodec.decodeAddress(word: t0W)
            let t1 = ABICodec.decodeAddress(word: t1W)
            let ts = metaRes[i * 3 + 2].flatMap { try? ABICodec.words(from: $0).first }.map { ABICodec.decodeInt(word: $0) } ?? 0
            uniqueTokens.insert(t0)
            uniqueTokens.insert(t1)
            rawEntries.append((p, g, t0, t1, ts))
        }

        let tokenList = Array(uniqueTokens)
        var tokCalls: [Multicall3Call] = []
        for t in tokenList {
            tokCalls.append(Multicall3Call(target: t, callData: ABICodec.encodeCall(selector: ABICodec.selSymbol)))
            tokCalls.append(Multicall3Call(target: t, callData: ABICodec.encodeCall(selector: ABICodec.selDecimals)))
        }
        let tokRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: preferredClient,
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: tokCalls
        )

        var symbols: [String: String] = [:]
        var decimals: [String: Int] = [:]
        for (i, t) in tokenList.enumerated() {
            symbols[t] = tokRes[i * 2].map { ABICodec.decodeStringOrBytes32(hexResult: $0) } ?? "?"
            decimals[t] = tokRes[i * 2 + 1].flatMap { try? ABICodec.words(from: $0).first }.map { Int(ABICodec.decodeUInt64(word: $0)) } ?? 18
        }

        return rawEntries.map { e in
            DiscoveredGauge(
                poolAddress: e.pool,
                gaugeAddress: e.gauge,
                token0: e.t0,
                token1: e.t1,
                symbol0: symbols[e.t0] ?? "?",
                symbol1: symbols[e.t1] ?? "?",
                decimals0: decimals[e.t0] ?? 18,
                decimals1: decimals[e.t1] ?? 18,
                tickSpacing: e.ts
            )
        }
    }
}
