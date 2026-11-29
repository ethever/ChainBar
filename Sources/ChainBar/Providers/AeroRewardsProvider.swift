import Foundation

actor AeroRewardsProvider: MonitorProvider {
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

    private struct DiscoveryCacheEntry: Sendable {
        let fetchedAt: Date
        let gauges: [DiscoveredGauge]
    }

    private struct FastGaugeTarget: Sendable {
        let gaugeAddress: String
        let supportsDirectEarned: Bool
        let tokenIDs: [String]
    }

    private var discoveryCache: [String: DiscoveryCacheEntry] = [:]
    private var activeGaugeCache: [String: [FastGaugeTarget]] = [:]
    private let discoveryTTL: TimeInterval = 600 // 10 min

    private static let stableSymbols: Set<String> = [
        "USDC", "USDT", "DAI", "USDS", "USDBC", "CRVUSD", "GHO", "LUSD", "FRAX", "PYUSD", "USDC.E"
    ]

    func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot {
        let account = try ABICodec.normalizeAddress(config.accountAddress)
        let activeKey = "\(config.id.uuidString)|\(config.rpcPool.cacheIdentity)|\(account)"
        let minBlock = (lastSnapshot?.monitorID == config.id) ? (lastSnapshot?.blockNumber ?? 0) : 0
        let expectedChain = (lastSnapshot?.monitorID == config.id) ? lastSnapshot?.chainID : nil

        // ULTRA-LEAN MULTICALL3 + MULTI-RPC FAST PATH:
        // Races configured RPCs (e.g. K of N) on ONE SINGLE atomic Multicall3 eth_call,
        // accepting only responses with blockNumber >= local minBlockNumber!
        if mode == .lightweight,
           !forceDiscovery,
           let last = lastSnapshot,
           last.monitorID == config.id,
           let targets = activeGaugeCache[activeKey],
           !targets.isEmpty {
            return try await fetchLightweight(
                config: config,
                account: account,
                targets: targets,
                base: last,
                minBlock: minBlock,
                expectedChain: expectedChain
            )
        }

        return try await fetchFull(
            config: config,
            account: account,
            activeKey: activeKey,
            minBlock: minBlock,
            expectedChain: expectedChain,
            forceDiscovery: forceDiscovery
        )
    }

    // MARK: - Lightweight Background Tick (1 SINGLE atomic Multi-RPC Multicall3 call!)

    private func fetchLightweight(
        config: MonitorItemConfig,
        account: String,
        targets: [FastGaugeTarget],
        base: MonitorSnapshot,
        minBlock: UInt64,
        expectedChain: UInt64?
    ) async throws -> MonitorSnapshot {
        let opts = config.aeroOptions
        let addrWord = try ABICodec.encodeAddressWord(account)

        var calls: [Multicall3Call] = []
        var directMap: [(isDirect: Bool, tokenCount: Int)] = []

        for t in targets {
            if t.supportsDirectEarned {
                calls.append(Multicall3Call(target: t.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddress, words: [addrWord])))
                calls.append(Multicall3Call(target: t.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selDeferredEmissions, words: [addrWord])))
                directMap.append((true, 0))
            } else {
                for tid in t.tokenIDs {
                    let tidWord = try ABICodec.encodeDecimalUInt256Word(tid)
                    calls.append(Multicall3Call(target: t.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
                }
                directMap.append((false, t.tokenIDs.count))
            }
        }

        let priceCallIndex: Int?
        if let pCall = ABICodec.pricePoolCall(for: opts.pricePool) {
            priceCallIndex = calls.count
            calls.append(pCall)
        } else {
            priceCallIndex = nil
        }

        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            calls: calls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = outcome.head
        let res = outcome.results

        var idx = 0
        var totalEarned = 0.0
        var totalDeferred = 0.0
        var perGaugeEarned: [String: Double] = [:]

        for (t, meta) in zip(targets, directMap) {
            if meta.isDirect {
                let earn = res[idx].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
                let defe = res[idx + 1].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
                totalEarned += earn
                totalDeferred += defe
                perGaugeEarned[t.gaugeAddress.lowercased()] = earn
                idx += 2
            } else {
                var sum = 0.0
                for _ in 0..<meta.tokenCount {
                    sum += res[idx].flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0
                    idx += 1
                }
                totalEarned += sum
                perGaugeEarned[t.gaugeAddress.lowercased()] = sum
            }
        }

        let aeroPriceUSD = priceCallIndex.flatMap { ABICodec.decodePricePoolUSD(hexResult: res[$0], pool: opts.pricePool) }
        let grandTotal = totalEarned + totalDeferred
        let totalUSD = aeroPriceUSD.map { grandTotal * $0 }
        let symbol = opts.rewardSymbol.isEmpty ? "AERO" : opts.rewardSymbol

        let statusBarText = config.statusBarDisplay.format(
            amount: grandTotal,
            symbol: symbol,
            usd: totalUSD,
            dailyAmount: base.rawDailyAmount,
            aprPercent: base.estimatedAPRPercent
        )

        let updatedPositions = base.aeroPositions.map { pos -> AeroPositionDetail in
            let sameGaugeCount = base.aeroPositions.filter { $0.gaugeAddress.caseInsensitiveCompare(pos.gaugeAddress) == .orderedSame }.count
            if sameGaugeCount == 1, let freshEarned = perGaugeEarned[pos.gaugeAddress.lowercased()] {
                return AeroPositionDetail(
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
                    deferredReward: totalDeferred
                )
            }
            return pos
        }

        let updatedMetrics = base.metrics.map { m -> KeyMetric in
            if m.label == "\(symbol) 链上价", let aeroPriceUSD {
                return KeyMetric(
                    label: m.label,
                    value: "\(NumberFormatterUtil.formatUSD(aeroPriceUSD)) (\(opts.pricePool.quoteSymbol))",
                    secondary: opts.pricePool.label
                )
            }
            return m
        }

        return MonitorSnapshot(
            monitorID: config.id,
            fetchedAt: Date(),
            blockNumber: head.blockNumber,
            blockTimestamp: head.blockTimestamp,
            chainID: head.chainID,
            usedMulticall3: head.usedMulticall3,
            usedRPCURL: outcome.winner.url,
            usedRPCLabel: outcome.winner.displayLabel,
            latencyMs: outcome.latencyMs,
            rawPrimaryAmount: grandTotal,
            rawPrimarySymbol: symbol,
            rawUSDValue: totalUSD,
            rawDailyAmount: base.rawDailyAmount,
            statusBarText: statusBarText,
            statusBarBadgeWarning: base.statusBarBadgeWarning,
            heroTitle: base.heroTitle,
            heroPrimaryValue: "\(NumberFormatterUtil.formatToken(grandTotal)) \(symbol)",
            heroSecondaryValue: totalUSD.map { "≈ \(NumberFormatterUtil.formatUSD($0))" },
            dailyRateText: base.dailyRateText,
            estimatedAPRPercent: base.estimatedAPRPercent,
            priceSourceSummary: base.priceSourceSummary,
            metrics: updatedMetrics,
            aeroPositions: updatedPositions,
            note: base.note
        )
    }

    // MARK: - Full Detail Refresh (Multi-RPC Racing + Multicall3 + Pure On-Chain Pricing)

    private func fetchFull(
        config: MonitorItemConfig,
        account: String,
        activeKey: String,
        minBlock: UInt64,
        expectedChain: UInt64?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot {
        let startTime = Date()
        let opts = config.aeroOptions
        let positionManager = try ABICodec.normalizeAddress(opts.positionManagerAddress)

        // 1. Discover gauges via Multi-RPC Multicall3 (cached 10 min)
        let gauges = try await resolveGauges(
            poolConfig: config.rpcPool,
            multicall3Address: config.multicall3Address,
            opts: opts,
            forceDiscovery: forceDiscovery
        )

        // 2. Race configured RPC pool on probe + on-chain price pool + block head (enforcing blockNumber >= minBlock!)
        let addrWord = try ABICodec.encodeAddressWord(account)
        var probeCalls: [Multicall3Call] = []
        probeCalls.reserveCapacity(gauges.count * 3 + 1)
        for g in gauges {
            probeCalls.append(Multicall3Call(target: g.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selStakedLength, words: [addrWord])))
            probeCalls.append(Multicall3Call(target: g.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddress, words: [addrWord])))
            probeCalls.append(Multicall3Call(target: g.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selDeferredEmissions, words: [addrWord])))
        }
        let priceCallIndex: Int?
        if let pCall = ABICodec.pricePoolCall(for: opts.pricePool) {
            priceCallIndex = probeCalls.count
            probeCalls.append(pCall)
        } else {
            priceCallIndex = nil
        }

        let probeOutcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            calls: probeCalls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = probeOutcome.head
        let probeResults = probeOutcome.results
        let winnerClient = probeOutcome.winnerClient
        let aeroPriceUSD = priceCallIndex.flatMap { ABICodec.decodePricePoolUSD(hexResult: probeResults[$0], pool: opts.pricePool) }

        struct ActiveGaugeHit {
            let gauge: DiscoveredGauge
            let stakedLen: Int
            let earnedDirect: Double?
            let deferred: Double
        }

        var activeHits: [ActiveGaugeHit] = []
        for (i, g) in gauges.enumerated() {
            let slenRaw = probeResults[i * 3]
            let earnRaw = probeResults[i * 3 + 1]
            let defRaw = probeResults[i * 3 + 2]

            let slen = slenRaw.flatMap { try? ABICodec.words(from: $0).first }.map { Int(ABICodec.decodeUInt64(word: $0)) } ?? 0
            let earn = earnRaw.flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) }
            let defe = defRaw.flatMap { try? ABICodec.decodeUInt256Scaled(hexResult: $0, decimals: 18) } ?? 0

            if slen > 0 || (earn ?? 0) > 0 || defe > 0 {
                activeHits.append(ActiveGaugeHit(gauge: g, stakedLen: slen, earnedDirect: earn, deferred: defe))
            }
        }

        // 3. Fetch stakedValues(account) + pool.slot0() via winning fast RPC (with automatic pool fallback)
        var detailCalls: [Multicall3Call] = []
        for hit in activeHits {
            detailCalls.append(Multicall3Call(target: hit.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selStakedValues, words: [addrWord])))
            detailCalls.append(Multicall3Call(target: hit.gauge.poolAddress, callData: ABICodec.encodeCall(selector: ABICodec.selSlot0)))
        }
        let detailRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: winnerClient,
            pool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            calls: detailCalls
        )

        struct GaugeDetail {
            let hit: ActiveGaugeHit
            let tokenIDs: [String]
            let sqrtPriceX96: Double
            let currentTick: Int
        }

        var gaugeDetails: [GaugeDetail] = []
        var allPositionsToQuery: [(gaugeIndex: Int, tokenID: String)] = []

        for (i, hit) in activeHits.enumerated() {
            let stakedHex = detailRes[i * 2]
            let slot0Hex = detailRes[i * 2 + 1]
            let tids = (stakedHex.flatMap { try? ABICodec.decodeUInt256Array(hexResult: $0) }) ?? []
            var sqrtP = 0.0
            var tick = 0
            if let s0 = slot0Hex, let w = try? ABICodec.words(from: s0), w.count >= 2 {
                sqrtP = ABICodec.decodeUInt256ToDouble(word: w[0]) / pow(2.0, 96.0)
                tick = ABICodec.decodeInt(word: w[1])
            }
            let gIdx = gaugeDetails.count
            gaugeDetails.append(GaugeDetail(hit: hit, tokenIDs: tids, sqrtPriceX96: sqrtP, currentTick: tick))
            for tid in tids {
                allPositionsToQuery.append((gIdx, tid))
            }
        }

        activeGaugeCache[activeKey] = gaugeDetails.map { gd in
            FastGaugeTarget(
                gaugeAddress: gd.hit.gauge.gaugeAddress,
                supportsDirectEarned: gd.hit.earnedDirect != nil,
                tokenIDs: gd.tokenIDs
            )
        }

        // 4. Fetch positions(tokenId) + per-tokenId earned via winning RPC
        var posCalls: [Multicall3Call] = []
        for item in allPositionsToQuery {
            let gd = gaugeDetails[item.gaugeIndex]
            let tidWord = try ABICodec.encodeDecimalUInt256Word(item.tokenID)
            posCalls.append(Multicall3Call(target: positionManager, callData: ABICodec.encodeCall(selector: ABICodec.selPositions, words: [tidWord])))
            let earnedArrData = try ABICodec.encodeEarnedSingleTokenArray(account: account, tokenID: item.tokenID)
            posCalls.append(Multicall3Call(target: gd.hit.gauge.gaugeAddress, callData: earnedArrData))
            posCalls.append(Multicall3Call(target: gd.hit.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
        }
        let posRes = try await RPCPoolClient.shared.executeMulticallWithFallback(
            preferredClient: winnerClient,
            pool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            calls: posCalls
        )

        // 5. 10-min on-chain lookback (tries winnerClient first, silently skips if pruned)
        let lookbackBlocks: UInt64 = (head.chainID == 8453) ? 300 : 50
        var pastEarnedTotal: Double? = nil
        var elapsedSeconds: Double? = nil

        if !activeHits.isEmpty && head.blockNumber > lookbackBlocks {
            let pastTag = "0x" + String(head.blockNumber - lookbackBlocks, radix: 16)
            var histCalls: [Multicall3Call] = []
            for gd in gaugeDetails {
                if gd.hit.earnedDirect != nil {
                    histCalls.append(Multicall3Call(target: gd.hit.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddress, words: [addrWord])))
                } else {
                    for tid in gd.tokenIDs {
                        if let tidWord = try? ABICodec.encodeDecimalUInt256Word(tid) {
                            histCalls.append(Multicall3Call(target: gd.hit.gauge.gaugeAddress, callData: ABICodec.encodeCall(selector: ABICodec.selEarnedAddressTokenId, words: [addrWord, tidWord])))
                        }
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
                if ok {
                    pastEarnedTotal = sumPast
                    elapsedSeconds = head.blockTimestamp - pastHead.blockTimestamp
                }
            }
        }

        // 6. Assemble positions & totals
        var positions: [AeroPositionDetail] = []
        var totalEarned = 0.0
        var totalDeferred = 0.0
        var totalLiquidityUSD = 0.0
        var hasLiquidityUSD = false
        var anyOutOfRange = false
        var perGaugeSummedRewards = [Int: Double]()

        for (pIdx, item) in allPositionsToQuery.enumerated() {
            let gd = gaugeDetails[item.gaugeIndex]
            let g = gd.hit.gauge
            let posHex = posRes[pIdx * 3]
            let earnArrHex = posRes[pIdx * 3 + 1]
            let earnSingleHex = posRes[pIdx * 3 + 2]

            var tickLower = 0
            var tickUpper = 0
            var liquidity = 0.0
            if let posHex, let w = try? ABICodec.words(from: posHex), w.count >= 8 {
                tickLower = ABICodec.decodeInt(word: w[5])
                tickUpper = ABICodec.decodeInt(word: w[6])
                liquidity = ABICodec.decodeUInt256ToDouble(word: w[7])
            }

            let inRange = liquidity > 0 && gd.currentTick >= tickLower && gd.currentTick < tickUpper
            if liquidity > 0 && !inRange {
                anyOutOfRange = true
            }

            let sqrtA = pow(1.0001, Double(tickLower) / 2.0)
            let sqrtB = pow(1.0001, Double(tickUpper) / 2.0)
            let sqrtP = gd.sqrtPriceX96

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

            let amt0 = raw0 / pow(10.0, Double(g.decimals0))
            let amt1 = raw1 / pow(10.0, Double(g.decimals1))

            let scale = pow(10.0, Double(g.decimals0 - g.decimals1))
            let p1Per0 = (sqrtP * sqrtP) * scale
            let pLower1Per0 = pow(1.0001, Double(tickLower)) * scale
            let pUpper1Per0 = pow(1.0001, Double(tickUpper)) * scale

            let s0Upper = g.symbol0.uppercased()
            let s1Upper = g.symbol1.uppercased()
            let t0IsStable = Self.stableSymbols.contains(s0Upper)
            let t1IsStable = Self.stableSymbols.contains(s1Upper)

            let priceUnitLabel: String
            let currentPrice: Double
            let rangeMin: Double
            let rangeMax: Double
            var liqUSD: Double? = nil

            if t0IsStable && !t1IsStable && p1Per0 > 0 {
                priceUnitLabel = "\(g.symbol0)/\(g.symbol1)"
                currentPrice = 1.0 / p1Per0
                let a = 1.0 / pUpper1Per0
                let b = 1.0 / pLower1Per0
                rangeMin = min(a, b)
                rangeMax = max(a, b)
                liqUSD = amt0 + amt1 * currentPrice
            } else if t1IsStable && !t0IsStable {
                priceUnitLabel = "\(g.symbol1)/\(g.symbol0)"
                currentPrice = p1Per0
                rangeMin = min(pLower1Per0, pUpper1Per0)
                rangeMax = max(pLower1Per0, pUpper1Per0)
                liqUSD = amt0 * currentPrice + amt1
            } else {
                priceUnitLabel = "\(g.symbol1)/\(g.symbol0)"
                currentPrice = p1Per0
                rangeMin = min(pLower1Per0, pUpper1Per0)
                rangeMax = max(pLower1Per0, pUpper1Per0)
            }

            if let liqUSD {
                totalLiquidityUSD += liqUSD
                hasLiquidityUSD = true
            }

            let posEarned: Double
            if let hex = earnArrHex, let v = try? ABICodec.decodeUInt256Scaled(hexResult: hex, decimals: 18) {
                posEarned = v
            } else if let hex = earnSingleHex, let v = try? ABICodec.decodeUInt256Scaled(hexResult: hex, decimals: 18) {
                posEarned = v
            } else if gd.tokenIDs.count == 1, let direct = gd.hit.earnedDirect {
                posEarned = direct
            } else {
                posEarned = 0
            }

            perGaugeSummedRewards[item.gaugeIndex, default: 0] += posEarned

            positions.append(AeroPositionDetail(
                tokenID: item.tokenID,
                poolAddress: g.poolAddress,
                gaugeAddress: g.gaugeAddress,
                token0Symbol: g.symbol0,
                token1Symbol: g.symbol1,
                tickSpacing: g.tickSpacing,
                tickLower: tickLower,
                tickUpper: tickUpper,
                currentTick: gd.currentTick,
                inRange: inRange,
                amount0: amt0,
                amount1: amt1,
                liquidityUSD: liqUSD,
                priceUnitLabel: priceUnitLabel,
                currentPrice: currentPrice,
                rangeMinPrice: rangeMin,
                rangeMaxPrice: rangeMax,
                earnedReward: posEarned,
                deferredReward: gd.tokenIDs.count == 1 ? gd.hit.deferred : 0
            ))
        }

        for (idx, gd) in gaugeDetails.enumerated() {
            if let direct = gd.hit.earnedDirect {
                totalEarned += direct
            } else {
                totalEarned += perGaugeSummedRewards[idx] ?? 0
            }
            totalDeferred += gd.hit.deferred
        }

        let grandTotalAERO = totalEarned + totalDeferred
        let totalUSD = aeroPriceUSD.map { grandTotalAERO * $0 }
        let symbol = opts.rewardSymbol.isEmpty ? "AERO" : opts.rewardSymbol

        var dailyRateText: String? = nil
        var dailyAeroValue: Double? = nil
        var estimatedAPR: Double? = nil
        if let past = pastEarnedTotal, let dt = elapsedSeconds, dt >= 30 {
            let delta = totalEarned - past
            if delta > 0 {
                let aeroPerDay = delta * (86400.0 / dt)
                dailyAeroValue = aeroPerDay
                if let p = aeroPriceUSD {
                    let usdPerDay = aeroPerDay * p
                    dailyRateText = "+\(NumberFormatterUtil.formatToken(aeroPerDay, maxDecimals: 2)) \(symbol)/天 · ~\(NumberFormatterUtil.formatUSD(usdPerDay))/天"
                    if hasLiquidityUSD && totalLiquidityUSD > 10 {
                        estimatedAPR = (usdPerDay * 365.0 / totalLiquidityUSD) * 100.0
                    }
                } else {
                    dailyRateText = "+\(NumberFormatterUtil.formatToken(aeroPerDay, maxDecimals: 2)) \(symbol)/天"
                }
            }
        }

        let statusBarText = config.statusBarDisplay.format(
            amount: grandTotalAERO,
            symbol: symbol,
            usd: totalUSD,
            dailyAmount: dailyAeroValue,
            aprPercent: estimatedAPR
        )

        let priceSummary: String? = opts.pricePool.poolType == .disabled
            ? nil
            : "\(opts.pricePool.label) (\(opts.pricePool.shortIdentifier))"

        var metrics: [KeyMetric] = []
        if hasLiquidityUSD {
            metrics.append(KeyMetric(
                label: "质押流动性",
                value: NumberFormatterUtil.formatUSD(totalLiquidityUSD),
                secondary: "\(positions.count) 个仓位"
            ))
        } else {
            metrics.append(KeyMetric(label: "质押仓位数", value: "\(positions.count)", secondary: nil))
        }
        if let aeroPriceUSD {
            metrics.append(KeyMetric(
                label: "\(symbol) 链上价",
                value: "\(NumberFormatterUtil.formatUSD(aeroPriceUSD)) (\(opts.pricePool.quoteSymbol))",
                secondary: opts.pricePool.label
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

        return MonitorSnapshot(
            monitorID: config.id,
            fetchedAt: Date(),
            blockNumber: head.blockNumber,
            blockTimestamp: head.blockTimestamp,
            chainID: head.chainID,
            usedMulticall3: head.usedMulticall3,
            usedRPCURL: probeOutcome.winner.url,
            usedRPCLabel: probeOutcome.winner.displayLabel,
            latencyMs: Int(Date().timeIntervalSince(startTime) * 1000),
            rawPrimaryAmount: grandTotalAERO,
            rawPrimarySymbol: symbol,
            rawUSDValue: totalUSD,
            rawDailyAmount: dailyAeroValue,
            statusBarText: statusBarText,
            statusBarBadgeWarning: anyOutOfRange,
            heroTitle: "待领 \(symbol) 奖励",
            heroPrimaryValue: "\(NumberFormatterUtil.formatToken(grandTotalAERO)) \(symbol)",
            heroSecondaryValue: totalUSD.map { "≈ \(NumberFormatterUtil.formatUSD($0))" },
            dailyRateText: dailyRateText,
            estimatedAPRPercent: estimatedAPR,
            priceSourceSummary: priceSummary,
            metrics: metrics,
            aeroPositions: positions,
            note: positions.isEmpty ? "未在该地址发现质押中的 Aero 流动性仓位（已扫描 \(gauges.count) 个活跃 Gauge）" : nil
        )
    }

    // MARK: - Discovery via Multi-RPC Multicall3

    private func resolveGauges(
        poolConfig: RPCPoolConfig,
        multicall3Address: String,
        opts: AeroTemplateOptions,
        forceDiscovery: Bool
    ) async throws -> [DiscoveredGauge] {
        let specificGauge = opts.specificGaugeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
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
            return try await fetchMetadataForPoolGauges(
                preferredClient: outcome.winnerClient,
                poolConfig: poolConfig,
                multicall3Address: multicall3Address,
                pairs: [(poolAddr, gaugeAddr)]
            )
        }

        let factoryAddr = try ABICodec.normalizeAddress(opts.clFactoryAddress)
        let cacheKey = "\(poolConfig.cacheIdentity)|\(factoryAddr.lowercased())"
        if !forceDiscovery, let cached = discoveryCache[cacheKey], Date().timeIntervalSince(cached.fetchedAt) < discoveryTTL {
            return cached.gauges
        }

        let lenOutcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: poolConfig,
            multicall3Address: multicall3Address,
            calls: [Multicall3Call(target: factoryAddr, callData: ABICodec.encodeCall(selector: ABICodec.selAllPoolsLength))]
        )
        guard let lenHex = lenOutcome.results[0] else { return [] }
        let totalPools = Int(ABICodec.decodeUInt64(word: try ABICodec.words(from: lenHex)[0]))
        guard totalPools > 0 else { return [] }

        let cap = min(totalPools, 600)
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

        var pairs: [(String, String)] = []
        for (p, gHex) in zip(pools, gaugeRes) {
            guard let gHex, let w = try? ABICodec.words(from: gHex).first else { continue }
            let gAddr = ABICodec.decodeAddress(word: w)
            if !ABICodec.isZeroAddress(gAddr) {
                pairs.append((p, gAddr))
            }
        }

        let discovered = try await fetchMetadataForPoolGauges(
            preferredClient: lenOutcome.winnerClient,
            poolConfig: poolConfig,
            multicall3Address: multicall3Address,
            pairs: pairs
        )
        discoveryCache[cacheKey] = DiscoveryCacheEntry(fetchedAt: Date(), gauges: discovered)
        return discovered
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
