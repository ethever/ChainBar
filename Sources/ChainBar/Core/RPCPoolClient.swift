import Foundation

enum RPCPoolError: LocalizedError, Sendable {
    case noEnabledEndpoints
    case staleBlock(highestReturned: UInt64, localBlock: UInt64)
    case allEndpointsFailed(String)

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
            return "所有已启用 RPC 节点请求均失败（最后错误：\(lastErr)）"
        }
    }
}

struct RPCPoolCallOutcome: Sendable {
    let head: ChainHeadInfo
    let results: [String?]
    let winner: RPCEndpoint
    let winnerClient: EthereumRPC
    let latencyMs: Int
}

struct RPCEndpointProbeResult: Equatable, Sendable {
    let endpointID: UUID
    let success: Bool
    let message: String
    let blockNumber: UInt64?
    let latencyMs: Int?
}

/// Coordinates multi-RPC racing, K-of-N random sampling, failover, round-robin,
/// and strict monotonic block-height filtering (blockNumber >= localMinBlock).
actor RPCPoolClient {
    static let shared = RPCPoolClient()

    private var roundRobinCounters: [String: Int] = [:]

    func executeMulticallWithHead(
        pool: RPCPoolConfig,
        multicall3Address: String,
        calls: [Multicall3Call],
        blockTag: String = "latest",
        minBlockNumber: UInt64 = 0,
        expectedChainID: UInt64? = nil
    ) async throws -> RPCPoolCallOutcome {
        let enabled = pool.enabledEndpoints
        guard !enabled.isEmpty else {
            throw RPCPoolError.noEnabledEndpoints
        }

        let timeout = TimeInterval(max(3, min(30, pool.requestTimeoutSeconds)))
        let enforceMonotonic = pool.requireMonotonicBlock && blockTag == "latest"

        let orderedWaves = buildWaves(for: enabled, pool: pool)

        var highestStaleBlock: UInt64? = nil
        var lastErrorDescription: String? = nil

        for wave in orderedWaves {
            let outcome = await runWave(
                endpoints: wave,
                multicall3Address: multicall3Address,
                calls: calls,
                blockTag: blockTag,
                timeout: timeout,
                enforceMonotonic: enforceMonotonic,
                minBlockNumber: minBlockNumber,
                expectedChainID: expectedChainID
            )
            switch outcome {
            case .winner(let result):
                return result
            case .noneValid(let staleMax, let lastErr):
                if let staleMax {
                    if let cur = highestStaleBlock {
                        highestStaleBlock = max(cur, staleMax)
                    } else {
                        highestStaleBlock = staleMax
                    }
                }
                if let lastErr {
                    lastErrorDescription = lastErr
                }
            }
        }

        if let highestStaleBlock, enforceMonotonic {
            throw RPCPoolError.staleBlock(highestReturned: highestStaleBlock, localBlock: minBlockNumber)
        }
        throw RPCPoolError.allEndpointsFailed(lastErrorDescription ?? "未知错误")
    }

    /// Runs a multicall without head using a preferred client first, falling back to other pool endpoints if needed.
    func executeMulticallWithFallback(
        preferredClient: EthereumRPC,
        pool: RPCPoolConfig,
        multicall3Address: String,
        calls: [Multicall3Call],
        blockTag: String = "latest"
    ) async throws -> [String?] {
        guard !calls.isEmpty else { return [] }
        do {
            return try await preferredClient.multicall3(calls, blockTag: blockTag)
        } catch {
            let timeout = TimeInterval(max(3, min(30, pool.requestTimeoutSeconds)))
            var lastErr: Error = error
            for ep in pool.enabledEndpoints where ep.url.trimmingCharacters(in: .whitespacesAndNewlines) != preferredClient.url.absoluteString {
                if let client = try? EthereumRPC(urlString: ep.url, multicall3Address: multicall3Address, timeout: timeout) {
                    do {
                        return try await client.multicall3(calls, blockTag: blockTag)
                    } catch {
                        lastErr = error
                    }
                }
            }
            throw lastErr
        }
    }

    /// Probes a single endpoint for Settings UI diagnostics
    func probeEndpoint(
        _ endpoint: RPCEndpoint,
        multicall3Address: String,
        timeout: TimeInterval = 6
    ) async -> RPCEndpointProbeResult {
        let start = Date()
        do {
            let rpc = try EthereumRPC(urlString: endpoint.url, multicall3Address: multicall3Address, timeout: timeout)
            let (head, _) = try await rpc.multicall3WithHead([])
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let mcText = head.usedMulticall3 ? "MC3" : "RPC"
            let age = max(0, Int(Date().timeIntervalSince1970 - head.blockTimestamp))
            return RPCEndpointProbeResult(
                endpointID: endpoint.id,
                success: true,
                message: "Chain \(head.chainID) · #\(head.blockNumber) (\(NumberFormatterUtil.formatRelativeAge(age))) · \(mcText) · \(ms)ms",
                blockNumber: head.blockNumber,
                latencyMs: ms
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
    }

    /// Probes all enabled endpoints concurrently
    func probeAllEnabled(
        pool: RPCPoolConfig,
        multicall3Address: String
    ) async -> [UUID: RPCEndpointProbeResult] {
        let enabled = pool.enabledEndpoints
        let timeout = TimeInterval(max(3, min(15, pool.requestTimeoutSeconds)))
        return await withTaskGroup(of: RPCEndpointProbeResult.self) { group in
            for ep in enabled {
                group.addTask {
                    await self.probeEndpoint(ep, multicall3Address: multicall3Address, timeout: timeout)
                }
            }
            var map: [UUID: RPCEndpointProbeResult] = [:]
            for await res in group {
                map[res.endpointID] = res
            }
            return map
        }
    }

    // MARK: - Wave Building & Racing

    private func buildWaves(for enabled: [RPCEndpoint], pool: RPCPoolConfig) -> [[RPCEndpoint]] {
        let offset: Int
        if pool.routingMode == .roundRobin {
            let key = pool.cacheIdentity
            let idx = roundRobinCounters[key, default: 0] % enabled.count
            roundRobinCounters[key] = (idx + 1) % enabled.count
            offset = idx
        } else {
            offset = 0
        }
        return Self.planWaves(for: enabled, mode: pool.routingMode, sampleCount: pool.sampleCount, roundRobinOffset: offset)
    }

    static func planWaves(
        for enabled: [RPCEndpoint],
        mode: RPCRoutingMode,
        sampleCount: Int,
        roundRobinOffset: Int = 0
    ) -> [[RPCEndpoint]] {
        guard !enabled.isEmpty else { return [] }
        switch mode {
        case .fastestKOfN:
            let shuffled = enabled.shuffled()
            let k = max(1, min(sampleCount, shuffled.count))
            return stride(from: 0, to: shuffled.count, by: k).map {
                Array(shuffled[$0..<min($0 + k, shuffled.count)])
            }
        case .raceAll:
            return [enabled]
        case .sequentialFailover:
            return enabled.map { [$0] }
        case .randomSingle:
            return enabled.shuffled().map { [$0] }
        case .roundRobin:
            let idx = roundRobinOffset % enabled.count
            let rotated = Array(enabled[idx...]) + Array(enabled[..<idx])
            return rotated.map { [$0] }
        }
    }

    private enum WaveResult: Sendable {
        case winner(RPCPoolCallOutcome)
        case noneValid(highestStale: UInt64?, lastError: String?)
    }

    private enum SingleAttemptResult: Sendable {
        case success(RPCPoolCallOutcome)
        case failure(String)
    }

    private func runWave(
        endpoints: [RPCEndpoint],
        multicall3Address: String,
        calls: [Multicall3Call],
        blockTag: String,
        timeout: TimeInterval,
        enforceMonotonic: Bool,
        minBlockNumber: UInt64,
        expectedChainID: UInt64?
    ) async -> WaveResult {
        if endpoints.count == 1, let only = endpoints.first {
            let attempt = await attemptSingle(
                endpoint: only,
                multicall3Address: multicall3Address,
                calls: calls,
                blockTag: blockTag,
                timeout: timeout
            )
            switch attempt {
            case .success(let outcome):
                if Self.isBlockAcceptable(outcome.head, enforceMonotonic: enforceMonotonic, minBlock: minBlockNumber, expectedChainID: expectedChainID) {
                    return .winner(outcome)
                }
                return .noneValid(highestStale: outcome.head.blockNumber, lastError: nil)
            case .failure(let msg):
                return .noneValid(highestStale: nil, lastError: msg)
            }
        }

        // Concurrent race: cancel remaining in-flight RPCs the instant a strictly newer block (> localBlock) arrives!
        return await withTaskGroup(of: SingleAttemptResult.self) { group in
            for ep in endpoints {
                group.addTask {
                    await self.attemptSingle(
                        endpoint: ep,
                        multicall3Address: multicall3Address,
                        calls: calls,
                        blockTag: blockTag,
                        timeout: timeout
                    )
                }
            }

            var highestStale: UInt64? = nil
            var lastErr: String? = nil

            for await result in group {
                switch result {
                case .success(let outcome):
                    if Self.isBlockAcceptable(outcome.head, enforceMonotonic: enforceMonotonic, minBlock: minBlockNumber, expectedChainID: expectedChainID) {
                        group.cancelAll()
                        return .winner(outcome)
                    } else {
                        if let cur = highestStale {
                            highestStale = max(cur, outcome.head.blockNumber)
                        } else {
                            highestStale = outcome.head.blockNumber
                        }
                    }
                case .failure(let msg):
                    lastErr = msg
                }
            }

            return .noneValid(highestStale: highestStale, lastError: lastErr)
        }
    }

    private func attemptSingle(
        endpoint: RPCEndpoint,
        multicall3Address: String,
        calls: [Multicall3Call],
        blockTag: String,
        timeout: TimeInterval
    ) async -> SingleAttemptResult {
        let start = Date()
        do {
            let client = try EthereumRPC(urlString: endpoint.url, multicall3Address: multicall3Address, timeout: timeout)
            let (head, res) = try await client.multicall3WithHead(calls, blockTag: blockTag)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return .success(RPCPoolCallOutcome(
                head: head,
                results: res,
                winner: endpoint,
                winnerClient: client,
                latencyMs: ms
            ))
        } catch {
            return .failure("[\(endpoint.displayLabel)] \(error.localizedDescription)")
        }
    }

    static func isBlockAcceptable(
        _ head: ChainHeadInfo,
        enforceMonotonic: Bool,
        minBlock: UInt64,
        expectedChainID: UInt64?
    ) -> Bool {
        guard enforceMonotonic else { return true }
        // Switching chains resets local watermark to 0, still requiring blockNumber > 0
        let effectiveLocalBlock: UInt64
        if let expectedChainID, head.chainID != expectedChainID {
            effectiveLocalBlock = 0
        } else {
            effectiveLocalBlock = minBlock
        }
        return head.blockNumber > effectiveLocalBlock
    }
}
