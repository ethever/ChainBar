import Foundation

struct TokenBalanceProvider: MonitorProvider {
    func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot {
        let account = try ABICodec.normalizeAddress(config.accountAddress)
        let opts = config.tokenBalanceOptions
        let addrWord = try ABICodec.encodeAddressWord(account)
        let mc3 = (try? ABICodec.normalizeAddress(config.multicall3Address)) ?? MonitorItemConfig.canonicalMulticall3
        let minBlock = (lastSnapshot?.monitorID == config.id) ? (lastSnapshot?.blockNumber ?? 0) : 0
        let expectedChain = (lastSnapshot?.monitorID == config.id) ? lastSnapshot?.chainID : nil

        let tokenAddrRaw = opts.tokenContractAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        var calls: [Multicall3Call] = []

        let isNative = tokenAddrRaw.isEmpty
        if isNative {
            calls.append(Multicall3Call(target: mc3, callData: ABICodec.encodeCall(selector: ABICodec.selGetEthBalance, words: [addrWord])))
        } else {
            let tokenAddr = try ABICodec.normalizeAddress(tokenAddrRaw)
            calls.append(Multicall3Call(target: tokenAddr, callData: ABICodec.encodeCall(selector: ABICodec.selBalanceOf, words: [addrWord])))
            calls.append(Multicall3Call(target: tokenAddr, callData: ABICodec.encodeCall(selector: ABICodec.selDecimals)))
            calls.append(Multicall3Call(target: tokenAddr, callData: ABICodec.encodeCall(selector: ABICodec.selSymbol)))
        }

        let canPiggybackPrice = opts.pricePool.poolType != .disabled
            && !opts.pricePool.useIndependentRPC
            && (!opts.pricePool.poolType.isQuoterMode || opts.pricePool.quoteInputMode == .fixedAmount)

        let priceCallIndex: Int?
        if canPiggybackPrice, let pCall = ABICodec.pricePoolCall(for: opts.pricePool) {
            priceCallIndex = calls.count
            calls.append(pCall)
        } else {
            priceCallIndex = nil
        }

        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: config.rpcPool,
            multicall3Address: mc3,
            calls: calls,
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = outcome.head
        let res = outcome.results

        let amount: Double
        let symbol: String
        if isNative {
            let balHex: String
            if let h = res[0] {
                balHex = h
            } else {
                balHex = try await outcome.winnerClient.getBalance(address: account)
            }
            amount = try ABICodec.decodeUInt256Scaled(hexResult: balHex, decimals: 18)
            symbol = opts.customSymbol.isEmpty ? nativeSymbol(for: head.chainID) : opts.customSymbol
        } else {
            guard let balHex = res[0] else {
                throw RPCError.invalidResponse("balanceOf 调用失败")
            }
            let dec = res[1].flatMap { try? ABICodec.words(from: $0).first }.map { Int(ABICodec.decodeUInt64(word: $0)) } ?? 18
            let fetchedSym = res[2].map { ABICodec.decodeStringOrBytes32(hexResult: $0) } ?? "TOKEN"
            symbol = opts.customSymbol.isEmpty ? fetchedSym : opts.customSymbol
            amount = try ABICodec.decodeUInt256Scaled(hexResult: balHex, decimals: dec)
        }

        let usdPrice: Double?
        if let priceCallIndex {
            usdPrice = ABICodec.decodePricePoolUSD(hexResult: res[priceCallIndex], pool: opts.pricePool, actualBalance: amount)
        } else if opts.pricePool.poolType != .disabled,
                  let pCall = ABICodec.pricePoolCall(for: opts.pricePool, actualBalance: amount) {
            var targetPool = opts.pricePool.useIndependentRPC ? (opts.pricePool.customRPCPool ?? .defaultBase()) : config.rpcPool
            targetPool.requireMonotonicBlock = false
            let priceMC3 = opts.pricePool.useIndependentRPC ? opts.pricePool.customMulticall3Address : mc3
            if let pOutcome = try? await RPCPoolClient.shared.executeMulticallWithHead(
                pool: targetPool,
                multicall3Address: priceMC3,
                calls: [pCall],
                blockTag: "latest",
                minBlockNumber: 0,
                expectedChainID: nil
            ), let hex = pOutcome.results.first ?? nil {
                usdPrice = ABICodec.decodePricePoolUSD(hexResult: hex, pool: opts.pricePool, actualBalance: amount)
            } else {
                usdPrice = nil
            }
        } else {
            usdPrice = nil
        }
        let totalUSD = usdPrice.map { amount * $0 }

        let statusText = config.statusBarDisplay.format(
            amount: amount,
            symbol: symbol,
            usd: totalUSD
        )

        let priceLabel = opts.pricePool.displayLabelWithQuoteHint(actualBalance: amount, tokenSymbol: symbol)
        var metrics: [KeyMetric] = [
            KeyMetric(label: "链 ID", value: "\(head.chainID)", secondary: nil),
            KeyMetric(label: "查询地址", value: NumberFormatterUtil.shortAddress(account), secondary: nil)
        ]
        if let usdPrice {
            metrics.append(KeyMetric(
                label: "\(symbol) 链上价",
                value: "\(NumberFormatterUtil.formatUSD(usdPrice)) (\(opts.pricePool.quoteSymbol))",
                secondary: priceLabel
            ))
        }

        let priceSummary = opts.pricePool.poolType == .disabled
            ? nil
            : "\(priceLabel) (\(opts.pricePool.shortIdentifier))"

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
            rawPrimaryAmount: amount,
            rawPrimarySymbol: symbol,
            rawUSDValue: totalUSD,
            rawDailyAmount: nil,
            statusBarText: statusText,
            statusBarBadgeWarning: false,
            heroTitle: "\(symbol) 余额",
            heroPrimaryValue: "\(NumberFormatterUtil.formatToken(amount)) \(symbol)",
            heroSecondaryValue: totalUSD.map { "≈ \(NumberFormatterUtil.formatUSD($0))" },
            dailyRateText: nil,
            estimatedAPRPercent: nil,
            priceSourceSummary: priceSummary,
            metrics: metrics,
            aeroPositions: [],
            note: nil
        )
    }

    private func nativeSymbol(for chainID: UInt64) -> String {
        switch chainID {
        case 56: return "BNB"
        case 137: return "POL"
        case 43114: return "AVAX"
        default: return "ETH"
        }
    }
}
