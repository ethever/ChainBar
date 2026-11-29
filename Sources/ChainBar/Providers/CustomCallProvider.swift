import Foundation

struct CustomCallProvider: MonitorProvider {
    func fetchSnapshot(
        config: MonitorItemConfig,
        mode: FetchMode,
        lastSnapshot: MonitorSnapshot?,
        forceDiscovery: Bool
    ) async throws -> MonitorSnapshot {
        let opts = config.customCallOptions
        let contract = try ABICodec.normalizeAddress(opts.contractAddress)
        let selector = try ABICodec.selectorFromSignatureOrHex(opts.functionSignature)
        let minBlock = (lastSnapshot?.monitorID == config.id) ? (lastSnapshot?.blockNumber ?? 0) : 0
        let expectedChain = (lastSnapshot?.monitorID == config.id) ? lastSnapshot?.chainID : nil

        var words: [String] = []
        if opts.passAccountAsFirstArg {
            words.append(try ABICodec.encodeAddressWord(config.accountAddress))
        }
        let calldata = ABICodec.encodeCall(selector: selector, words: words)

        let outcome = try await RPCPoolClient.shared.executeMulticallWithHead(
            pool: config.rpcPool,
            multicall3Address: config.multicall3Address,
            calls: [Multicall3Call(target: contract, allowFailure: true, callData: calldata)],
            blockTag: "latest",
            minBlockNumber: minBlock,
            expectedChainID: expectedChain
        )
        let head = outcome.head
        guard let hexRes = outcome.results[0] else {
            throw RPCError.invalidResponse("合约调用回退或返回空数据")
        }

        let scaled = try ABICodec.decodeUInt256Scaled(hexResult: hexRes, decimals: max(0, min(opts.decimals, 36)))
        let unit = opts.unitLabel.trimmingCharacters(in: .whitespaces)
        let suffix = unit.isEmpty ? "" : " \(unit)"
        let statusText = config.statusBarDisplay.format(
            amount: scaled,
            symbol: unit.isEmpty ? nil : unit,
            usd: nil
        )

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
            rawPrimaryAmount: scaled,
            rawPrimarySymbol: unit.isEmpty ? nil : unit,
            rawUSDValue: nil,
            rawDailyAmount: nil,
            statusBarText: statusText,
            statusBarBadgeWarning: false,
            heroTitle: opts.functionSignature,
            heroPrimaryValue: "\(NumberFormatterUtil.formatToken(scaled))\(suffix)",
            heroSecondaryValue: "Selector 0x\(selector)",
            dailyRateText: nil,
            estimatedAPRPercent: nil,
            priceSourceSummary: nil,
            metrics: [
                KeyMetric(label: "目标合约", value: NumberFormatterUtil.shortAddress(contract), secondary: nil),
                KeyMetric(label: "精度", value: "\(opts.decimals) decimals", secondary: nil)
            ],
            aeroPositions: [],
            note: nil
        )
    }
}
